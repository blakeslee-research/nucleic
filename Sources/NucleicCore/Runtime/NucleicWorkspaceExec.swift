import Foundation
import HydrangeaWorkspaceRuntime

/// Workspaces and process launch behind the SDK's workspace-exec port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.3): the SDK's ``WorkspaceExecAdapter`` (C1 D5) over the app's pieces, ``ProcessHost`` for host
/// runs, ``ContainerManager`` (through ``NucleicContainerExecProvider``) for containerized ones, and
/// the tool endpoint as the control-socket binder (``NucleicEndpointBinder``).
///
/// - `prepare` takes a local lease on the container: the provider brings it up and binds its control
///   socket to the server the run's endpoint lease is registered on (`ContainerControlPlane.bringUp`);
///   a host workspace needs nothing. The prepared workspace carries the lease id.
/// - `launch` runs the process on the host, or `exec`s it in the container as the spec's user, with
///   the lease's owner as the exec's typed attribution. The workspace's instrumentation env sits
///   under the spec's own env, which wins.
/// - `attachRun`/`release` carry the container's attached-run registration (macOS) and the
///   `finished(name:)` bookkeeping that arms its idle timer, as the lease's attach and release.
///   The attachment owns the run's ``ContainerTurnActivityPublisher`` and turns the manager's
///   restart outcome into a ``WorkspaceRunLoss`` (A2 P6); `noteRunActivity` feeds the publisher and
///   `detachRun` ends both ahead of `release`.
/// - `diagnoseAbnormalExit` is `diagnoseContainerKill` in the port's DTO; `probeControlPlane` and
///   `requestRecovery` are the manager's control-plane probe and its control-plane and network
///   recovery, by workspace name (A2 P9 prerequisites). `servesContainers` is "a container manager
///   is wired".
/// - `launch(_:in:as:observing:)` carries a run's spawn observer to the engine's phase reports.
///
/// Every backend's containerized run goes through this port (A2 P6): `prepare` with the run's tool
/// lease, `attachRun`, `launch`, then `detachRun` and `release` at teardown. Host runs still launch
/// on the backend's own ``ProcessHost`` until A2 P11.
///
/// The SDK's errors become ``BackendError/spawnFailed(_:)`` with the same wording as before. A `.vm`
/// placement is served by the workspace host's VM provider when a VM manager is wired (C1 X1), and
/// fails as a spawn failure without one.
public final class NucleicWorkspaceExec: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    /// The SDK adapter every call goes through.
    public let adapter: WorkspaceExecAdapter

    /// - Parameters:
    ///   - containerManager: nil for hosts with no sandbox; a containerized placement then throws.
    ///   - endpoint: the endpoint whose leases bind a container's control socket. Without it a
    ///     container is brought up with no control plane, as the registry-less backend paths do.
    ///   - macVMManager: serves the `.vm` placement through the workspace host over this manager
    ///     (`NucleicWorkspaceHost.vmExecProvider()`, C1 X1), under the manager's admission and idle
    ///     policy (C1 D6, `MacVMWorkspaceExecProvider`); nil (or off macOS) leaves `.vm` unserved.
    public init(
        processHost: ProcessHost = ProcessHost(), containerManager: ContainerManager?,
        endpoint: NucleicToolEndpoint?, macVMManager: MacVMManager? = nil,
        remote: (any WorkspaceExecProvider)? = nil
    ) {
        self.adapter = WorkspaceExecAdapter(
            launcher: processHost,
            providers: WorkspaceExecAdapter.Providers(
                containers: containerManager.map { NucleicContainerExecProvider(manager: $0) },
                vms: macVMManager.flatMap {
                    NucleicWorkspaceHost(managing: nil, macVMManager: $0).vmExecProvider()
                },
                remote: remote),
            binder: endpoint.map { NucleicEndpointBinder(endpoint: $0) })
        // The session's container execs may run on a leased workspace (C5 P10): the tool endpoint's
        // platform tools consult this router before running a command here.
        let leased = NucleicLeasedWorkspaces()
        self.leased = leased
        endpoint?.leasedExec.install(
            route: { try await leased.route($0) }, end: { await leased.end($0) })
        // And so may the session's VM execs (`mac_vm_exec` / `linux_vm_exec`, C5 §8.20).
        endpoint?.leasedExec.installVM(route: { try await leased.routeVM($0) })
    }

    /// A port over a ready-made adapter (a test's fake provider), with nothing leased.
    init(adapter: WorkspaceExecAdapter) {
        self.adapter = adapter
        self.leased = NucleicLeasedWorkspaces()
    }

    /// The borrower side of cross-host workspace leases (C5 P10); the app configures it once the
    /// Hydrangea node runs, and until then it routes nothing.
    public let leased: NucleicLeasedWorkspaces

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint lease: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        do {
            return try await adapter.prepare(placement, session: session, endpoint: lease)
        } catch let error as WorkspaceExecError {
            throw BackendError.spawnFailed(error.description)
        }
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        do {
            let startedAt = AgentExecTap.isInstalled ? Date() : nil
            let handle = try await adapter.launch(spec, in: workspace, as: user)
            noteAgentLaunch(spec, in: workspace, handle: handle, startedAt: startedAt)
            return handle
        } catch let error as WorkspaceExecError {
            throw BackendError.spawnFailed(error.description)
        }
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        await adapter.attachRun(workspace, onLost: onLost)
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        await adapter.attachRun(workspace, onLoss: onLoss)
    }

    public func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        adapter.noteRunActivity(
            attachment, kind, atUptimeNanos: atUptimeNanos, expectsActivity: expectsActivity)
    }

    public func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async {
        AgentExecTap.ledger.ended(lease: workspace.leaseID)
        await adapter.detachRun(workspace, attachment: attachment)
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        AgentExecTap.ledger.ended(lease: workspace.leaseID)
        await adapter.release(workspace, attachment: attachment)
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        await adapter.diagnoseAbnormalExit(workspace)
    }

    public var servesContainers: Bool { adapter.servesContainers }

    public func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle {
        do {
            let startedAt = AgentExecTap.isInstalled ? Date() : nil
            let handle = try await adapter.launch(spec, in: workspace, as: user, observing: observation)
            noteAgentLaunch(spec, in: workspace, handle: handle, startedAt: startedAt)
            return handle
        } catch let error as WorkspaceExecError {
            throw BackendError.spawnFailed(error.description)
        }
    }

    public func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe? {
        await adapter.probeControlPlane(workspace)
    }

    public func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async {
        await adapter.requestRecovery(workspace, recovery)
    }
}

extension NucleicWorkspaceExec {
    /// The workspace port a backend launches its containerized runs through (A2 P6): the composed
    /// host's when one is threaded, else a private port over the backend's own container manager
    /// whose binder is `endpoint`, the endpoint the backend leased its tools from (so the private
    /// port binds a container's control socket to that lease's server, as the backend's own
    /// `ContainerControlPlane.bringUp` did). A foreign endpoint binds nothing.
    ///
    /// The app's thin alias over the plugin kit's ``RunWorkspaces/resolved(host:fallback:)``: only
    /// the hostless fallback is app-shaped.
    static func resolved(
        host: (any HydrangeaRuntimeHost)?, processHost: ProcessHost,
        containerManager: ContainerManager?, endpoint: any HydrangeaToolEndpointPort
    ) -> any HydrangeaWorkspaceExecPort {
        RunWorkspaces.resolved(host: host) {
            NucleicWorkspaceExec(
                processHost: processHost, containerManager: containerManager,
                endpoint: endpoint as? NucleicToolEndpoint)
        }
    }
}

extension ContainerKillDiagnosis {
    /// The app's kill-diagnosis shape for the port's post-mortem: the inverse of the provider's
    /// mapping, with the zeroed CPU reading `ContainerManager.diagnoseContainerKill` reports, so a
    /// backend's kill message reads exactly what the manager's own diagnosis gave.
    init(_ diagnosis: WorkspaceExitDiagnosis) {
        self.init(
            containerRunning: diagnosis.running, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                ContainerResourceSample(
                    cpuPercent: 0, memoryUsedBytes: $0.memoryUsedBytes,
                    memoryTotalBytes: $0.memoryTotalBytes)
            })
    }
}

extension ProcessHost: WorkspaceProcessLauncher {}

extension NucleicWorkspaceExec {
    /// Render once into a tool result after waiting for the command.
    static func completionNote(for handle: any ProcessHandle) -> String? {
        completionNote((handle as? any WorkspaceExecCompletionNoting)?.completionNote)
    }

    static func completionNote(_ completionNote: WorkspaceExecCompletionNote?) -> String? {
        guard let note = completionNote else {
            return nil
        }
        switch note {
        case .writeBackPending(let host): return "Write-back pending on \(host)."
        case .parked(let host, let paths, let pending):
            let listed = paths.prefix(5).joined(separator: ", ")
                + (paths.count > 5 ? ", and \(paths.count - 5) more" : "")
            let parked = "Write-back from \(host) parked \(paths.count == 1 ? "1 path" : "\(paths.count) paths") "
                + "you also edited (\(listed)): your versions stayed, and the guest's are set aside in "
                + "Parked Edits."
            return pending ? parked + " The rest of its write-back is pending." : parked
        }
    }
}

/// The borrower side of cross-host workspace leases for this app (hydrangea/docs/
/// HYDRANGEA_LEASES_C5_PLAN.md §3, C5 P10): routes a session's `linux_container exec` onto another
/// device's workspace when this Mac should not run it, through the SDK's
/// ``MeshWorkspaceExecProvider`` over the Hydrangea node's lease client.
///
/// Late-bound: the node does not exist when the workspace port is built, so `configure` supplies
/// the pieces once it does, and until then (and on a Mac that never borrows) nothing is routed.
/// The grantor is chosen by the node (`leaseGrantorCandidates`, the P7 placement over the peers'
/// presence), and the node falls to the next candidate on a refusal. A lease is kept per session and
/// container name, so a second command lands in the same warm guest; the session's end releases them.
public final class NucleicLeasedWorkspaces: @unchecked Sendable {
    struct Wiring: Sendable {
        /// The node's lease client; nil while the node does not yet know its own device.
        var client: @Sendable () async -> (any WorkspaceLeaseClient)?
        var offer: MeshWorkspaceExecProvider.Offer
        var candidates: MeshWorkspaceExecProvider.Candidates
        var laneCursor: MeshWorkspaceExecProvider.LaneCursor
        var ownerGeneration: @Sendable (SessionID) async -> UInt64?
        /// Whether this command should run on a leased workspace rather than here.
        var shouldLease: @Sendable (LeasedContainerExec) async -> Bool
        /// The same decision for a VM exec (C5 §8.20): the class is borrowable, and this Mac cannot
        /// or should not run the VM itself.
        var shouldLeaseVM: @Sendable (LeasedVMExec) async -> Bool = { _ in false }
    }

    private struct Key: Hashable {
        let session: SessionID
        let name: String
    }

    private let lock = NSLock()
    private var wiring: Wiring?
    private var built: MeshWorkspaceExecProvider?
    private var leases: [Key: WorkspaceLease] = [:]

    public init() {}

    func configure(_ wiring: Wiring) {
        lock.withLock {
            self.wiring = wiring
            built = nil
        }
    }

    /// The SDK provider over the node's client, built when the client first exists.
    private func resolvedProvider() async -> (MeshWorkspaceExecProvider, Wiring)? {
        let (wiring, existing) = lock.withLock { (self.wiring, built) }
        guard let wiring else { return nil }
        if let existing { return (existing, wiring) }
        guard let client = await wiring.client() else { return nil }
        return lock.withLock {
            // Two callers racing to build it share the first.
            if let built { return (built, wiring) }
            let provider = MeshWorkspaceExecProvider(
                client: client, offer: wiring.offer, candidates: wiring.candidates,
                laneCursor: wiring.laneCursor)
            built = provider
            return (provider, wiring)
        }
    }

    /// Runs `exec` on a leased workspace, or nil to run it here: leasing is not configured, the
    /// command should stay local, or no candidate would take the lease (every grantor refused, or
    /// none qualifies), in which case the command simply runs on this Mac as before.
    func route(_ exec: LeasedContainerExec) async throws -> (any ProcessHandle)? {
        guard let (provider, wiring) = await resolvedProvider(), await wiring.shouldLease(exec) else {
            return nil
        }
        return try await run(
            .container(exec.spec), key: Key(session: exec.session, name: exec.logicalName),
            session: exec.session, argv: exec.argv, workdir: exec.workdir, provider: provider,
            wiring: wiring)
    }

    /// As ``route(_:)`` for a VM exec (C5 §8.20): the same router, the same lease table, the VM's
    /// own portable spec. The lease is kept per session and VM name, so the next `mac_vm_exec` or
    /// `linux_vm_exec` lands in the same warm guest on the same lender.
    func routeVM(_ exec: LeasedVMExec) async throws -> (any ProcessHandle)? {
        guard let (provider, wiring) = await resolvedProvider(), await wiring.shouldLeaseVM(exec) else {
            return nil
        }
        let spec = WorkspaceSpec.vm(VMSpec(
            name: exec.logicalName, guestOS: exec.guestOS, cpus: exec.cpus, memoryGiB: exec.memoryGiB,
            workdir: exec.workdir, idleTimeout: 600, guestUser: ""))
        return try await run(
            spec, key: Key(session: exec.session, name: "vm:\(exec.guestOS.rawValue):" + exec.logicalName),
            session: exec.session, argv: exec.argv, workdir: exec.workdir, provider: provider,
            wiring: wiring)
    }

    /// The shared tail of both routes: the session's lease for `key` (asked for once, then reused),
    /// and one command on it.
    private func run(
        _ spec: WorkspaceSpec, key: Key, session: SessionID, argv: [String], workdir: String,
        provider: MeshWorkspaceExecProvider, wiring: Wiring
    ) async throws -> (any ProcessHandle)? {
        var lease = lock.withLock { leases[key] }
        if lease == nil {
            do {
                lease = try await provider.acquire(
                    spec, for: session, ownerGeneration: await wiring.ownerGeneration(session),
                    kind: .run)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
            lock.withLock { leases[key] = lease }
        }
        guard let lease else { return nil }
        do {
            return try await provider.exec(
                WorkspaceExec(
                    argv: argv, workdir: workdir, stdin: .closed,
                    attribution: WorkspaceExecAttribution(sessionID: session)),
                in: lease)
        } catch {
            // A lease that is gone (lost, released) is dropped, and the next command asks again.
            lock.withLock { leases[key] = nil }
            throw error
        }
    }

    /// The session ended: release every workspace it borrowed.
    func end(_ session: SessionID) async {
        let doomed = lock.withLock { () -> [WorkspaceLease] in
            let keys = leases.keys.filter { $0.session == session }
            return keys.compactMap { leases.removeValue(forKey: $0) }
        }
        guard !doomed.isEmpty, let (provider, _) = await resolvedProvider() else { return }
        for lease in doomed { await provider.release(lease) }
    }
}

/// The app's container manager as the adapter's container provider (C1 D5): a lease is the manager's
/// `ensureRunning` (with the control plane brought up in the platform's order) and its release is
/// `finished(name:)`, exactly the busy count the backends keep today. The portable
/// `ContainerWorkspaceManager` (W5) replaces this with a native conformance.
///
/// It supervises attached runs (A2 P6): on macOS an attachment is the manager's attached-run
/// registration plus the run's ``ContainerTurnActivityPublisher``, both of which the backends used to
/// hold. The publisher's raw-output feed is wired to the run's process handle as `exec` returns it,
/// and the manager's emergency-restart outcome becomes a ``WorkspaceRunLoss`` that is current while
/// the registration is attached and the lapsed activity has not resumed (the checks each backend's
/// `deliverContainerRestartOutcome` made).
///
/// Leases carry generation 0: the attached-run registration captures the container's emergency
/// generation itself. A `.pin` lease is served like a run lease; the app's background-wait pins are
/// `holdForBackgroundWait`, which no port call reaches.
final class NucleicContainerExecProvider: WorkspaceRunSupervisingProvider, WorkspaceRecoveringProvider,
    @unchecked Sendable
{
    let manager: ContainerManager
    #if os(macOS)
    /// One attached run: its registration, the activity publisher it owns, and the process handle
    /// the publisher's raw-output feed is wired to (once launched).
    private final class Attached: @unchecked Sendable {
        let registration: ContainerAttachedRunRegistration
        let publisher: ContainerTurnActivityPublisher
        weak var handle: ContainerizedProcessHandle?

        init(registration: ContainerAttachedRunRegistration, publisher: ContainerTurnActivityPublisher) {
            self.registration = registration
            self.publisher = publisher
        }
    }

    private let lock = NSLock()
    /// Keyed by attachment id (the registration's UUID).
    private var attached: [String: Attached] = [:]
    /// The attachment a lease's run holds, for `exec` to wire the handle and stamp the attempt.
    private var attachmentByLease: [UUID: String] = [:]
    #endif

    init(manager: ContainerManager) {
        self.manager = manager
    }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition {
        guard case .container(let container) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        let ready = try await ContainerControlPlane.bringUp(
            spec: container, manager: manager, binding: endpoint)
        #if os(Linux)
        let physical = ready.containerName
        #else
        let physical = await manager.physicalName(of: ready.containerName)
        #endif
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: ready.containerName, workspaceClass: container.role),
            physicalName: physical, generation: 0, owner: owner, ownerGeneration: ownerGeneration,
            kind: .run, acquiredAt: Date())
        return WorkspaceAcquisition(lease: lease, hostShellSocketPath: ready.hostShellSocketPath)
    }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        try await acquire(spec, for: owner, ownerGeneration: ownerGeneration, endpoint: nil).lease
    }

    func release(_ lease: WorkspaceLease) async {
        await manager.finished(name: lease.workspace.name)
    }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        await attach(lease) { _ in await onLost() }
    }

    func attach(
        _ lease: WorkspaceLease, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        #if os(macOS)
        let leaseID = lease.id
        guard
            let registration = await manager.registerContainerAttachedRun(
                sessionID: lease.owner, containerName: lease.workspace.name,
                deliverRestartOutcome: { [weak self] outcome in
                    guard let loss = self?.loss(for: outcome, leaseID: leaseID) else { return }
                    await onLoss(loss)
                })
        else { return nil }
        let attachment = WorkspaceRunAttachment(id: registration.id.uuidString, leaseID: leaseID)
        let publisher = ContainerTurnActivityPublisher(manager: manager, registration: registration)
        lock.withLock {
            attached[attachment.id] = Attached(registration: registration, publisher: publisher)
            attachmentByLease[leaseID] = attachment.id
        }
        publisher.start()
        return attachment
        #else
        _ = (lease, onLoss)
        return nil
        #endif
    }

    func detach(_ attachment: WorkspaceRunAttachment) async {
        #if os(macOS)
        let run: Attached? = lock.withLock {
            guard let run = attached.removeValue(forKey: attachment.id) else { return nil }
            if let leaseID = attachment.leaseID, attachmentByLease[leaseID] == attachment.id {
                attachmentByLease[leaseID] = nil
            }
            return run
        }
        guard let run else { return }
        run.handle?.setRawActivityObserver(nil)
        run.publisher.stop()
        await manager.unregisterContainerAttachedRun(run.registration)
        #else
        _ = attachment
        #endif
    }

    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        #if os(macOS)
        guard let publisher = lock.withLock({ attached[attachment.id]?.publisher }) else { return }
        publisher.publish(
            kind, at: atUptimeNanos ?? DispatchTime.now().uptimeNanoseconds,
            expectsActivity: expectsActivity)
        #else
        _ = (attachment, kind, atUptimeNanos, expectsActivity)
        #endif
    }

    #if os(macOS)
    /// The loss a restart outcome means for the run attached through `leaseID`, or nil when the
    /// outcome is not for that run's registration (it was detached, or a newer one took its place).
    private func loss(for outcome: ContainerRestartOutcome, leaseID: UUID) -> WorkspaceRunLoss? {
        let id = outcome.registrationID.uuidString
        guard let run = lock.withLock({ attached[id] }),
            run.registration.containerName == outcome.containerName,
            run.registration.generation.generation == outcome.generation,
            run.registration.generation.handleID == outcome.handleID
        else { return nil }
        let publisher = run.publisher
        return WorkspaceRunLoss(
            attachment: WorkspaceRunAttachment(id: id, leaseID: leaseID), message: outcome.message,
            isCurrent: { [weak self] in
                guard self?.isAttached(id) == true else { return false }
                return outcome.activityEpoch.map { publisher.isCurrentExhaustion($0) } ?? true
            })
    }

    private func isAttached(_ id: String) -> Bool {
        lock.withLock { attached[id] != nil }
    }
    #endif

    /// Every exec is attributed to the lease owner, as the adapter built it: the kernel-gate subject
    /// and the trace bind every session exec, including those of projects that are not
    /// lock-controlled (owner decision 2026-10-16, which reverses P6's env-key rule).
    ///
    /// A run's spawn observer arrives on the exec (``WorkspaceSpawnObservation``, through
    /// `launch(_:in:as:observing:)`). The env-carried spawn-attempt key is still honoured for a
    /// caller that sets it: it is stripped from the child env and becomes the attempt id and the
    /// ``ContainerSpawnPhaseHooks`` observer, as at the engine boundary before.
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        var exec = exec
        let envAttemptID = exec.env.removeValue(forKey: ContainerSpawnPhaseHooks.environmentKey)
        let spawnAttemptID = exec.attribution?.spawnAttemptID ?? envAttemptID
        exec.attribution = exec.attribution.map {
            WorkspaceExecAttribution(sessionID: $0.sessionID, spawnAttemptID: spawnAttemptID)
        }
        if exec.onPhaseReport == nil {
            exec.onPhaseReport = ContainerSpawnPhaseHooks.shared.phaseObserver(attemptID: envAttemptID)
        }
        #if os(Linux)
        // The LinuxSupport stub has only the app-shaped exec (and refuses every call).
        return try await manager.exec(
            name: lease.workspace.name, workdir: exec.workdir, env: exec.env, argv: exec.argv,
            uid: exec.user?.uid, gid: exec.user?.gid)
        #else
        #if os(macOS)
        let run: Attached? = lock.withLock {
            attachmentByLease[lease.id].flatMap { attached[$0] }
        }
        // The attempt carries the attached generation from here, as the backend stamped it right
        // after registering (reserving has no deadline, so only the attempt's record moves).
        if let run {
            exec.onPhaseReport?(
                WorkspaceExecPhaseReport(
                    phase: .reserving, generation: run.registration.generation.generation))
        }
        #endif
        let handle = try await manager.exec(lease.workspace.name, exec)
        #if os(macOS)
        if let run, let containerHandle = handle as? ContainerizedProcessHandle {
            run.handle = containerHandle
            let publisher = run.publisher
            containerHandle.setRawActivityObserver { [weak publisher] nanos in
                publisher?.publish(.rawOutput, at: nanos)
            }
        }
        #endif
        return handle
        #endif
    }

    func probeControlPlane(of workspace: WorkspaceID) async -> WorkspaceControlPlaneProbe? {
        guard workspace.workspaceClass.isContainer else { return nil }
        return await manager.probeControlPlane(name: workspace.name)
    }

    /// The manager's own recovery policy decides (drain, re-probe, then restart or reset).
    func requestRecovery(of workspace: WorkspaceID, _ recovery: WorkspaceRecovery) async {
        guard workspace.workspaceClass.isContainer else { return }
        switch recovery {
        case .controlPlane:
            await NucleicWorkspaceHost(managing: manager, macVMManager: nil)
                .requestControlPlaneRecovery(.containers, name: workspace.name)
        case .network(let hostname):
            await manager.requestNetworkRecovery(name: workspace.name, hostname: hostname)
        }
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isContainer else { return nil }
        let diagnosis = await manager.diagnoseContainerKill(name: workspace.name)
        return WorkspaceExitDiagnosis(
            running: diagnosis.containerRunning, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                WorkspaceResourceSample(
                    memoryUsedBytes: $0.memoryUsedBytes, memoryTotalBytes: $0.memoryTotalBytes)
            })
    }
}

/// The tool endpoint as the control-socket binder (C1 plan §5.2): a run's lease token resolves to
/// the approval server it is registered on, which ``ApprovalServerBinder`` binds. D1 swaps this for
/// the SDK endpoint's binder; nothing on the workspace side changes.
struct NucleicEndpointBinder: WorkspaceEndpointBinder {
    let endpoint: NucleicToolEndpoint

    func serves(_ ref: WorkspaceEndpointRef) async -> Bool {
        await endpoint.server(forToken: ref.token) != nil
    }

    func bind(_ ref: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        guard let server = await endpoint.server(forToken: ref.token) else {
            throw BackendError.spawnFailed(
                "the run's tool endpoint lease was released (control endpoint unreachable)")
        }
        return try await ApprovalServerBinder(server: server).bind(ref, to: channel)
    }

    func isListening(_ ref: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async -> Bool {
        guard let server = await endpoint.server(forToken: ref.token) else { return false }
        return await ApprovalServerBinder(server: server).isListening(ref, on: channel)
    }

    func noteHostShellSocket(_ ref: WorkspaceEndpointRef, path: String?) async {
        await endpoint.noteHostShellSocket(forToken: ref.token, path: path)
    }
}
