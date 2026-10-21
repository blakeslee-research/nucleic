import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

public enum WorkspaceLeaseRuntimeError: Error, Sendable, Equatable {
    case checkoutUnavailable(SessionID)
    case invalidWorktree
}

/// Grantor's local-provider bridge. A worktree lease whose checkout is already there (the grantor
/// follows the session's lane as its standby, or for an earlier lease) is acquired at once with
/// the checkout mounted: the prepared checkout (C5 P8), and the grant carries the provider's own
/// hold. Otherwise acquisition is deferred: publishing the grant starts the forward lane, whose
/// reset must finish before the guest can mount its checkout; the grantor then calls `prepare` as
/// soon as the lane reports the checkout, and the first command acquires only if that has not
/// happened (or failed).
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
    private var runFactory: (any WorkspaceRunBackendFactory)?

    /// Install the host's plugin backend factory before serving run leases.
    public func configureRuns(_ factory: any WorkspaceRunBackendFactory) { runFactory = factory }

    public func run(_ request: LeaseRunRequest, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        guard let entry = entries[lease.id], let factory = runFactory else {
            throw WorkspaceLeaseRefusalError(.workspaceFailed, detail: "Run leases are not configured")
        }
        let local = try await acquired(lease)
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        let workdir = entry.offer.spec.worktree?.guestPath ?? entry.offer.spec.workdir ?? "/"
        let workspaces = WorkspaceRunLeaseExec(provider: entry.provider, lease: local, workdir: workdir)
        return try WorkspaceRunLeaseProcess(request: request, lease: local,
            specification: entry.resolution.spec, workspaces: workspaces, workdir: workdir, factory: factory)
    }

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
        if let prior = adopting {
            // Adoption (C5 P9): the fenced lease's guest is still warm here. The new owner's
            // lease takes the same workspace (same class and logical name, so the provider hands
            // back the guest it already runs) with the checkout mounted at the same path; the lane
            // service resets that checkout, in place, to the new owner's lane. The prior hold is
            // retired by the grantor once this returns. A prior this server does not hold, or a
            // different workspace, is an adoption that has expired.
            guard let old = entries[prior.id], old.offer.sessionID == offer.sessionID,
                old.offer.spec.logicalName == offer.spec.logicalName,
                old.resolution.spec.workspaceClass == kind
            else { throw WorkspaceLeaseRefusalError(.adoptionExpired) }
        }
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
        if let worktree = offer.spec.worktree, let tree = await checkout(worktree.sessionID) {
            // The prepared checkout: no reset to wait for, so no deferral and no logical hold.
            let spec = try Self.mount(resolution.spec, tree: tree, guestPath: worktree.guestPath)
            let local = try await provider.acquire(
                spec, for: offer.sessionID, ownerGeneration: offer.ownerGeneration, kind: .run)
            entries[local.id] = Entry(offer: offer, resolution: resolution, provider: provider, local: local)
            return (local, WorkspaceLeaseResolution(
                spec: spec, architecture: resolution.architecture, emulated: resolution.emulated,
                guestWorktreePath: worktree.guestPath))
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
        let local = try await acquired(lease)
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        return try await entry.provider.exec(exec, in: local)
    }

    /// The grantor's lane reported the checkout (C5 P8): acquire a deferred workspace now, so the
    /// first command finds it held. A failure is left for that command to retry and report.
    public func prepare(_ lease: WorkspaceLease) async {
        guard let entry = entries[lease.id], entry.local == nil, entry.offer.spec.worktree != nil
        else { return }
        _ = try? await acquired(lease)
    }

    /// The provider's hold for `lease`, acquiring it (once, shared by concurrent callers) when the
    /// lease's acquisition was deferred.
    private func acquired(_ lease: WorkspaceLease) async throws -> WorkspaceLease {
        guard let entry = entries[lease.id] else { throw WorkspaceExecError.unknownLease }
        if let existing = entry.local { return existing }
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
        let local: WorkspaceLease
        do { local = try await task.value }
        catch {
            entries[lease.id]?.acquiring = nil
            throw error
        }
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        entries[lease.id]?.local = local
        entries[lease.id]?.acquiring = nil
        return local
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
