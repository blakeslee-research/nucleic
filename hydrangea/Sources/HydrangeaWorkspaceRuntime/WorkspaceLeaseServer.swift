import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

public enum WorkspaceLeaseRuntimeError: Error, Sendable, Equatable {
    case checkoutUnavailable(SessionID)
    case invalidWorktree
}

/// Grantor's local-provider bridge. Acquisition is deferred for worktree leases: publishing the
/// grant starts the forward lane, whose reset must finish before the guest can mount its checkout.
public actor WorkspaceLeaseServer: WorkspaceLeaseServing {
    public nonisolated let leasableClasses: Set<WorkspaceClass>
    private let resolver: any WorkspaceLeaseSpecResolver
    private let provider: @Sendable (WorkspaceClass) -> (any WorkspaceExecProvider)?
    private let checkout: @Sendable (SessionID) async -> URL?
    private struct Entry {
        let offer: WorkspaceLeaseOffer
        let resolution: WorkspaceLeaseResolution
        let provider: any WorkspaceExecProvider
        var local: WorkspaceLease?
        var acquiring: Task<WorkspaceLease, Error>?
    }
    private var entries: [UUID: Entry] = [:]

    public init(
        leasableClasses: Set<WorkspaceClass>, resolver: any WorkspaceLeaseSpecResolver,
        provider: @escaping @Sendable (WorkspaceClass) -> (any WorkspaceExecProvider)?,
        checkout: @escaping @Sendable (SessionID) async -> URL?
    ) {
        self.leasableClasses = leasableClasses.subtracting([.host])
        self.resolver = resolver
        self.provider = provider
        self.checkout = checkout
    }

    public func acquire(_ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?) async throws
        -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution) {
        guard let kind = WorkspaceClass(rawValue: offer.spec.workspaceClass),
            leasableClasses.contains(kind), let provider = provider(kind)
        else { throw WorkspaceLeaseRefusalError(.servingDisabled) }
        if let worktree = offer.spec.worktree {
            guard worktree.sessionID == offer.sessionID, worktree.guestPath.hasPrefix("/"),
                worktree.guestPath != "/" else { throw WorkspaceLeaseRuntimeError.invalidWorktree }
        }
        // P8 owns adoption and must validate/reset the warm checkout before reusing a guest.
        guard adopting == nil else { throw WorkspaceLeaseRefusalError(.workspaceFailed) }
        let resolution = try await resolver.resolve(offer.spec, for: offer)
        guard resolution.spec.workspaceClass == kind else {
            throw WorkspaceLeaseRefusalError(.unsupportedClass)
        }
        if offer.spec.worktree == nil {
            let local = try await provider.acquire(
                resolution.spec, for: offer.sessionID, ownerGeneration: offer.ownerGeneration, kind: .run)
            entries[local.id] = Entry(offer: offer, resolution: resolution, provider: provider, local: local)
            return (local, resolution)
        }
        let hold = WorkspaceLease(
            id: offer.leaseID, workspace: WorkspaceID(name: offer.spec.logicalName, workspaceClass: kind),
            physicalName: offer.spec.logicalName, generation: 0, owner: offer.sessionID,
            ownerGeneration: offer.ownerGeneration, acquiredAt: Date())
        entries[hold.id] = Entry(offer: offer, resolution: resolution, provider: provider)
        return (hold, WorkspaceLeaseResolution(
            spec: resolution.spec, architecture: resolution.architecture, emulated: resolution.emulated,
            guestWorktreePath: offer.spec.worktree?.guestPath ?? resolution.guestWorktreePath))
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        guard let entry = entries[lease.id] else { throw WorkspaceExecError.unknownLease }
        let local: WorkspaceLease
        if let existing = entry.local { local = existing }
        else {
            let task: Task<WorkspaceLease, Error>
            if let existing = entry.acquiring { task = existing }
            else {
                let checkout = self.checkout
                task = Task {
                    var spec = entry.resolution.spec
                    if let worktree = entry.offer.spec.worktree {
                        guard let tree = await checkout(worktree.sessionID) else {
                            throw WorkspaceLeaseRuntimeError.checkoutUnavailable(worktree.sessionID)
                        }
                        spec = try Self.mount(spec, tree: tree, guestPath: worktree.guestPath)
                    }
                    return try await entry.provider.acquire(
                        spec, for: lease.owner, ownerGeneration: lease.ownerGeneration, kind: .run)
                }
                entries[lease.id]?.acquiring = task
            }
            do { local = try await task.value }
            catch {
                entries[lease.id]?.acquiring = nil
                throw error
            }
            guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
            entries[lease.id]?.local = local
            entries[lease.id]?.acquiring = nil
        }
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        return try await entry.provider.exec(exec, in: local)
    }

    public func release(_ lease: WorkspaceLease) async {
        guard let entry = entries.removeValue(forKey: lease.id) else { return }
        if let local = entry.local { await entry.provider.release(local) }
        else if let task = entry.acquiring, let local = try? await task.value {
            await entry.provider.release(local)
        }
    }

    private static func mount(_ spec: WorkspaceSpec, tree: URL, guestPath: String) throws -> WorkspaceSpec {
        switch spec {
        case .host: throw WorkspaceLeaseRuntimeError.invalidWorktree
        case .container(let s):
            return .container(ContainerSpec(
                name: s.name, image: s.image,
                mounts: s.mounts.filter { $0.container != guestPath } + [
                    .init(host: tree.path, container: guestPath, readOnly: false)],
                workdir: s.workdir, env: s.env, idleTimeout: s.idleTimeout,
                agentHomeStaging: s.agentHomeStaging, agentHomeWritable: s.agentHomeWritable,
                cpus: s.cpus, memoryGiB: s.memoryGiB, runAsUID: s.runAsUID, runAsGID: s.runAsGID,
                role: s.role, relayedSockets: s.relayedSockets, extensions: s.extensions))
        case .vm(let s):
            return .vm(VMSpec(
                name: s.name, guestOS: s.guestOS, cpus: s.cpus, memoryGiB: s.memoryGiB,
                diskGiB: s.diskGiB, mounts: s.mounts.filter { $0.guestPath != guestPath } + [
                    .init(host: tree.path, name: "lease-checkout", readOnly: false,
                          recreateHostPath: false, guestPath: guestPath)],
                workdir: s.workdir, env: s.env, idleTimeout: s.idleTimeout, guestUser: s.guestUser,
                baseImage: s.baseImage, display: s.display))
        }
    }
}
