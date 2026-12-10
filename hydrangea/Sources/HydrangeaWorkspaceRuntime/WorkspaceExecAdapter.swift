import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

/// Launches host-placed processes. The embedding app injects its process host until A2 P11 moves
/// one into the SDK.
public protocol WorkspaceProcessLauncher: Sendable {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle
}

extension ToolEndpointLease {
    /// The lease as the workspace side names it: its token.
    public var workspaceEndpoint: WorkspaceEndpointRef { WorkspaceEndpointRef(token: token) }
}

/// The SDK's workspace-exec port (HYDRANGEA_RUNTIME_PORT §3.3, C1 plan §5.1): a port call becomes
/// lease, exec and post-mortem calls on the host's providers, one per family of workspaces.
///
/// - `prepare` takes a local ``WorkspaceLease`` on the workspace for the session (the provider
///   brings it up and binds the run's endpoint to its control channel through the binder), records
///   it, and returns its id on the prepared workspace. A host workspace needs nothing.
/// - `launch` builds a ``WorkspaceExec`` whose attribution is the lease's owner, so the gate binding
///   and the trace never depend on the hook env naming the session. The workspace's instrumentation
///   env sits under the spec's own env, which wins.
/// - `attachRun`/`release` are the provider's attach, then detach and release of the lease.
///   Release is idempotent.
/// - `diagnoseAbnormalExit` asks the provider by workspace identity, so it answers after release.
public final class WorkspaceExecAdapter: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    /// The providers a host serves placements through; `nil` = the host has no such service, and
    /// a placement of that family fails with ``WorkspaceExecError/noProvider(_:)``.
    public struct Providers: Sendable {
        public var containers: (any WorkspaceExecProvider)?
        public var vms: (any WorkspaceExecProvider)?
        public var remote: (any WorkspaceExecProvider)?

        public init(
            containers: (any WorkspaceExecProvider)? = nil, vms: (any WorkspaceExecProvider)? = nil,
            remote: (any WorkspaceExecProvider)? = nil
        ) {
            self.containers = containers
            self.vms = vms
            self.remote = remote
        }
    }

    private let launcher: any WorkspaceProcessLauncher
    private let providers: Providers
    private let binder: (any WorkspaceEndpointBinder)?
    private let hostWorkdir: @Sendable () -> String
    private let lock = NSLock()
    private var leases: [UUID: WorkspaceLease] = [:]
    private var remoteLeases: Set<UUID> = []
    private let ownerGeneration: @Sendable (SessionID) async -> UInt64?

    /// - Parameters:
    ///   - binder: serves the run's tool endpoint. Without one, workspaces come up with no control
    ///     plane, as the registry-less paths do.
    ///   - hostWorkdir: a host workspace's working directory.
    public init(
        launcher: any WorkspaceProcessLauncher, providers: Providers = Providers(),
        binder: (any WorkspaceEndpointBinder)? = nil,
        hostWorkdir: @escaping @Sendable () -> String = { FileManager.default.currentDirectoryPath },
        ownerGeneration: @escaping @Sendable (SessionID) async -> UInt64? = { _ in nil }
    ) {
        self.launcher = launcher
        self.providers = providers
        self.binder = binder
        self.hostWorkdir = hostWorkdir
        self.ownerGeneration = ownerGeneration
    }

    /// The lease `prepare` took for `workspace`, while it is held.
    public func lease(for workspace: PreparedWorkspace) -> WorkspaceLease? {
        guard let id = workspace.leaseID else { return nil }
        return lock.withLock { leases[id] }
    }

    /// Leases this adapter holds (prepared and not yet released).
    public var heldLeaseCount: Int { lock.withLock { leases.count } }

    // MARK: HydrangeaWorkspaceExecPort

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        let instrumentation = endpoint?.hookEnv ?? [:]
        switch placement {
        case .host:
            return PreparedWorkspace(
                placement: placement, workdir: hostWorkdir(), instrumentationEnv: instrumentation)
        case .container(let spec):
            let acquired = try await acquire(
                .container(spec), from: providers.containers, session: session, endpoint: endpoint)
            return PreparedWorkspace(
                placement: placement, workdir: spec.workdir,
                containerName: acquired.lease.workspace.name, instrumentationEnv: instrumentation,
                hostShellSocketPath: acquired.hostShellSocketPath, leaseID: acquired.lease.id)
        case .vm(let spec):
            let acquired = try await acquire(
                .vm(spec), from: providers.vms, session: session, endpoint: endpoint)
            // An empty workdir is the guest user's home (VMSpec.workdir == nil).
            return PreparedWorkspace(
                placement: placement, workdir: spec.workdir ?? "",
                instrumentationEnv: instrumentation,
                hostShellSocketPath: acquired.hostShellSocketPath, leaseID: acquired.lease.id)
        }
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        try await launch(spec, in: workspace, as: user, observation: nil)
    }

    /// The observed launch (A2 P9 prerequisites): the exec carries the attempt on its lease-owner
    /// attribution and reports its phases to the observer. A host launch has no phases to report.
    public func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle {
        try await launch(spec, in: workspace, as: user, observation: observation)
    }

    /// A container provider is configured.
    public var servesContainers: Bool { providers.containers != nil }

    /// The workspace's provider, when it can probe, asked by workspace identity (so it answers
    /// after release, like ``diagnoseAbnormalExit(_:)``).
    public func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe? {
        guard let id = Self.workspaceID(of: workspace),
            let provider = providerForWorkspace(workspace) as? any WorkspaceRecoveringProvider
        else { return nil }
        return await provider.probeControlPlane(of: id)
    }

    /// Forwarded to the workspace's provider by identity; a provider that cannot recover ignores it.
    public func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async {
        guard let id = Self.workspaceID(of: workspace),
            let provider = providerForWorkspace(workspace) as? any WorkspaceRecoveringProvider
        else { return }
        await provider.requestRecovery(of: id, recovery)
    }

    private func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observation: WorkspaceSpawnObservation?
    ) async throws -> any ProcessHandle {
        let env = workspace.instrumentationEnv.merging(spec.env) { _, new in new }
        let provider: (any WorkspaceExecProvider)?
        let defaultUser: WorkspaceUser?
        switch workspace.placement {
        case .host:
            return try await launcher.launch(
                ProcessSpec(
                    executable: spec.executable, args: spec.args, cwd: spec.cwd, env: env,
                    stdinMode: spec.stdinMode, removeFromEnvironment: spec.removeFromEnvironment))
        case .container(let container):
            provider = providerForWorkspace(workspace)
            defaultUser = Self.defaultUser(of: container)
        case .vm:
            provider = providerForWorkspace(workspace)
            defaultUser = nil
        }
        guard let provider else {
            throw WorkspaceExecError.noProvider(workspace.placement.workspaceClass)
        }
        guard let lease = lease(for: workspace) else { throw WorkspaceExecError.unknownLease }
        let exec = WorkspaceExec(
            argv: [spec.executable] + spec.args, env: env, workdir: workspace.workdir,
            user: user ?? defaultUser, stdin: spec.stdinMode,
            attribution: WorkspaceExecAttribution(
                sessionID: lease.owner, spawnAttemptID: observation?.attemptID),
            onPhaseReport: observation?.onPhase)
        return try await provider.exec(exec, in: lease)
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        guard let provider = providerForWorkspace(workspace), let lease = lease(for: workspace),
            let attachment = await provider.attach(lease, onLost: onLost)
        else { return nil }
        return attachment.leaseID == nil
            ? WorkspaceRunAttachment(id: attachment.id, leaseID: lease.id) : attachment
    }

    /// A supervising provider attaches with the loss callback and owns the run's activity record;
    /// any other provider's `onLost` reports ``WorkspaceRunLoss/genericMessage``. The loss always
    /// names the attachment this method returned.
    public func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        guard let provider = providerForWorkspace(workspace), let lease = lease(for: workspace)
        else { return nil }
        let attached = AttachmentCell()
        let attachment: WorkspaceRunAttachment?
        if let supervising = provider as? any WorkspaceRunSupervisingProvider {
            attachment = await supervising.attach(lease) { loss in
                await onLoss(
                    WorkspaceRunLoss(
                        attachment: attached.value ?? loss.attachment, message: loss.message,
                        isCurrent: loss.isCurrent))
            }
        } else {
            attachment = await provider.attach(lease) {
                guard let attachment = attached.value else { return }
                await onLoss(
                    WorkspaceRunLoss(attachment: attachment, message: WorkspaceRunLoss.genericMessage))
            }
        }
        guard let attachment else { return nil }
        let normalized = attachment.leaseID == nil
            ? WorkspaceRunAttachment(id: attachment.id, leaseID: lease.id) : attachment
        attached.value = normalized
        return normalized
    }

    public func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        guard let id = attachment.leaseID, let lease = lock.withLock({ leases[id] }),
            let provider = (lock.withLock { remoteLeases.contains(id) }
                ? providers.remote : provider(for: lease.workspace.workspaceClass))
                as? any WorkspaceRunSupervisingProvider
        else { return }
        provider.noteRunActivity(
            attachment, kind, atUptimeNanos: atUptimeNanos, expectsActivity: expectsActivity)
    }

    public func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async {
        guard let provider = providerForWorkspace(workspace), workspace.leaseID != nil else { return }
        await provider.detach(attachment)
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        guard let provider = providerForWorkspace(workspace), let id = workspace.leaseID,
            let lease = lock.withLock({ leases.removeValue(forKey: id) })
        else { return }
        let now = tombstoneClock()
        lock.withLock {
            if remoteLeases.remove(id) != nil { rememberReleasedRemoteLocked(id, now: now) }
        }
        if let attachment { await provider.detach(attachment) }
        await provider.release(lease)
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        // A remote lease is diagnosed by the remote provider, also after its release (the
        // tombstone): the local provider never ran it (OPT-0.7.4).
        guard let provider = providerForWorkspace(workspace) else { return nil }
        switch workspace.placement {
        case .host:
            return nil
        case .container(let spec):
            return await provider.diagnoseExit(
                of: WorkspaceID(name: workspace.containerName ?? spec.name, workspaceClass: spec.role))
        case .vm(let spec):
            return await provider.diagnoseExit(
                of: WorkspaceID(name: spec.name, workspaceClass: spec.workspaceClass))
        }
    }

    // MARK: Internals

    /// The identity `diagnoseAbnormalExit` asks by; nil for a host workspace.
    private static func workspaceID(of workspace: PreparedWorkspace) -> WorkspaceID? {
        switch workspace.placement {
        case .host:
            return nil
        case .container(let spec):
            return WorkspaceID(name: workspace.containerName ?? spec.name, workspaceClass: spec.role)
        case .vm(let spec):
            return WorkspaceID(name: spec.name, workspaceClass: spec.workspaceClass)
        }
    }

    private func acquire(
        _ spec: WorkspaceSpec, from provider: (any WorkspaceExecProvider)?, session: SessionID,
        endpoint: ToolEndpointLease?
    ) async throws -> WorkspaceAcquisition {
        let binding = endpoint.flatMap { lease in
            binder.map { WorkspaceEndpointBinding(binder: $0, endpoint: lease.workspaceEndpoint) }
        }
        let generation = await ownerGeneration(session)
        let acquired: WorkspaceAcquisition
        var remote = false
        do {
            guard let provider else { throw WorkspaceExecError.noProvider(spec.workspaceClass) }
            acquired = try await provider.acquire(
                spec, for: session, ownerGeneration: generation, endpoint: binding)
        } catch {
            let unavailable: Bool
            if case WorkspaceExecError.noProvider = error { unavailable = true }
            else if let refusal = error as? WorkspaceLeaseRefusalError {
                unavailable = refusal.reason == .capacity
            } else { unavailable = false }
            guard unavailable, let fallback = providers.remote else { throw error }
            acquired = try await fallback.acquire(
                spec, for: session, ownerGeneration: generation, endpoint: binding)
            remote = true
        }
        lock.withLock { leases[acquired.lease.id] = acquired.lease }
        if remote { lock.withLock { _ = remoteLeases.insert(acquired.lease.id) } }
        // The platform tools (host shells, scratch containers) read the relayed socket's host path.
        if let binding {
            await binding.binder.noteHostShellSocket(
                binding.endpoint, path: acquired.hostShellSocketPath)
        }
        return acquired
    }

    private func provider(for placement: WorkspacePlacement) -> (any WorkspaceExecProvider)? {
        switch placement {
        case .host: return nil
        case .container: return providers.containers
        case .vm: return providers.vms
        }
    }

    private func providerForWorkspace(_ workspace: PreparedWorkspace) -> (any WorkspaceExecProvider)? {
        if let id = workspace.leaseID, lock.withLock({
            remoteLeases.contains(id) || releasedRemoteLocked(id, now: tombstoneClock())
        }) {
            return providers.remote
        }
        return provider(for: workspace.placement)
    }

    // MARK: Released remote leases (OPT-0.7.4)

    /// How many released remote lease ids are remembered, and for how long: enough for the
    /// post-mortem that follows a release (`diagnoseAbnormalExit`, a late probe) to still reach the
    /// remote provider, bounded so a long-lived adapter does not grow.
    static let releasedRemoteLimit = 256
    static let releasedRemoteLifetime: TimeInterval = 10 * 60

    /// Remote lease ids released here, oldest first, with when. Guarded by `lock`.
    private var releasedRemote: [(id: UUID, at: Date)] = []
    /// The tombstones' clock; tests replace it before use.
    var tombstoneClock: @Sendable () -> Date = { Date() }

    private func rememberReleasedRemoteLocked(_ id: UUID, now: Date) {
        pruneReleasedRemoteLocked(now: now)
        releasedRemote.append((id, now))
        if releasedRemote.count > Self.releasedRemoteLimit {
            releasedRemote.removeFirst(releasedRemote.count - Self.releasedRemoteLimit)
        }
    }

    private func releasedRemoteLocked(_ id: UUID, now: Date) -> Bool {
        pruneReleasedRemoteLocked(now: now)
        return releasedRemote.contains { $0.id == id }
    }

    private func pruneReleasedRemoteLocked(now: Date) {
        guard let first = releasedRemote.first,
            now.timeIntervalSince(first.at) >= Self.releasedRemoteLifetime
        else { return }
        releasedRemote.removeAll { now.timeIntervalSince($0.at) >= Self.releasedRemoteLifetime }
    }

    /// Released remote lease ids still remembered (tests).
    var releasedRemoteCount: Int { lock.withLock { releasedRemote.count } }

    private func provider(for workspaceClass: WorkspaceClass) -> (any WorkspaceExecProvider)? {
        switch workspaceClass {
        case .host: return nil
        case .sessionContainer, .controlContainer, .scratchContainer: return providers.containers
        case .macOSVM, .linuxVM: return providers.vms
        }
    }

    /// The container's own user when the spec names one: a uid or gid alone pairs with 0, as the
    /// container exec always did.
    private static func defaultUser(of spec: ContainerSpec) -> WorkspaceUser? {
        guard spec.runAsUID != nil || spec.runAsGID != nil else { return nil }
        return WorkspaceUser(uid: spec.runAsUID ?? 0, gid: spec.runAsGID ?? 0)
    }
}

/// A provider that supervises the runs attached to its workspaces (A2 P6): it reports why it lost a
/// run (``WorkspaceRunLoss``) and owns the run's turn-activity record, which the run feeds through
/// ``WorkspaceExecAdapter/noteRunActivity(_:_:atUptimeNanos:expectsActivity:)``. The record and the
/// loss callback live from `attach` until `detach`.
public protocol WorkspaceRunSupervisingProvider: WorkspaceExecProvider {
    /// Attach a run to the workspace `lease` holds. `onLoss` fires when the provider replaced or
    /// restarted the workspace under it; nil when the workspace has no such notion.
    func attach(
        _ lease: WorkspaceLease, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment?
    /// Record one of the attached run's progress milestones; never suspends.
    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?)
}

/// The adapter's normalized attachment, set once `attach` returns it.
private final class AttachmentCell: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: WorkspaceRunAttachment?
    var value: WorkspaceRunAttachment? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension WorkspacePlacement {
    /// The class of workspace this placement asks for.
    public var workspaceClass: WorkspaceClass {
        switch self {
        case .host: return .host
        case .container(let spec): return spec.role
        case .vm(let spec): return spec.workspaceClass
        }
    }
}
