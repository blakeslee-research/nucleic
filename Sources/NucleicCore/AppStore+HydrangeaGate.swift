import Foundation
import HydrangeaCore
import HydrangeaNode

// os.Logger on Darwin; the stderr shim (PortableLogging.swift) elsewhere.
#if canImport(os)
import os
#endif

/// The gate sink's cumulative shed count as of the last batch fed to the trace, so each batch
/// reports only what was shed since.
@MainActor
enum HydrangeaGateTraceFeed {
    private static var lastShed: UInt64 = 0

    /// The last `environment` observation per (container, session), so the CLI's exec start can
    /// add its pid to what the gate last said about the container (C3 A3).
    struct Key: Hashable {
        let container: String
        let session: SessionID
    }
    static var environments: [Key: HydrangeaTraceEnvironment] = [:]

    /// The sink the engines report attributed execs and stops through (C3 E1): one per node, so a
    /// re-created node closes the previous node's before installing its own.
    static var engineSink: WorkspaceTraceSink?
    /// How many sinks have been installed this process, for the exactly-once-per-node check.
    static var engineSinkInstalls = 0

    static func takeShed(total: UInt64) -> UInt64 {
        defer { lastShed = total }
        return total > lastShed ? total - lastShed : 0
    }
}

/// Kernel gate G3 (docs/HYDRANGEAOS_KERNEL_GATE.md): the app's side of the SDK's
/// `HydrangeaGateCoordinator` (the workspace host's instance, ``hydrangeaGateCoordinator``).
/// Lock events flow in through the host's `NucleicWorkspaceHost.gateLockEventHandler` (C1 D6),
/// chained off the lock manager's single event handler in `activateMergeQueue`; gate events flow
/// out through ``hydrangeaGateEventsDidArrive(_:)``.
@MainActor
extension AppStore {
    /// The workspace host's gate coordinator, reached through the container manager (C1 D6: the
    /// host owns it, and the store holds the manager the host built, not the host). `nil` with no
    /// container manager, or one whose engine has no guest gate (Linux, wslc): nothing is gated.
    nonisolated var hydrangeaGateCoordinator: HydrangeaGateCoordinator? {
        #if os(Linux)
        nil
        #else
        containerManager?.gateCoordinator
        #endif
    }

    /// Wire the coordinator to this store: the lock table and session facts it projects (the
    /// app's ``NucleicGateDelegate``), and the one consumer of its event sink. Called once from
    /// `activateConflictArbitration()`.
    func activateHydrangeaGate() async {
        installHydrangeaTraceBrokerFeed()
        guard let coordinator = hydrangeaGateCoordinator else { return }
        await coordinator.install(NucleicGateDelegate(store: self))
        guard await coordinator.claimEventConsumer() else { return }
        let stream = coordinator.sink.stream
        Task { [weak self] in
            for await batch in stream {
                guard let self else { return }
                self.hydrangeaGateEventsDidArrive(batch)
            }
        }
    }

    // A lock grant or release re-projects every container's gate policy through the host's
    // `NucleicWorkspaceHost.gateLockEventHandler(_:)` (C1 D6), which `activateMergeQueue` chains off
    // the lock manager's event handler.

    /// The single entry point for kernel gate events. For now every event is appended to the
    /// `com.nucleic` / `gate` diagnostic log (`GATEEVENT …`; `log stream --predicate 'subsystem ==
    /// "com.nucleic" AND category == "gate"'`), would-denies and denials at a level that persists,
    /// then handed to ``surfaceHydrangeaGateEventsInFeed(_:)``.
    func hydrangeaGateEventsDidArrive(_ events: [HydrangeaGateEvent]) {
        for e in events {
            let who = e.sessionID?.short ?? "-"
            let op = e.writeOperation.map { " op=\($0)" } ?? ""
            switch e.verdict {
            case .denied:
                gateLog.error(
                    "GATEEVENT \(e.containerID, privacy: .public) session=\(who, privacy: .public) \(e.kind.rawValue, privacy: .public)\(op, privacy: .public) DENIED \(e.target, privacy: .public) comm=\(e.command, privacy: .public) pid=\(e.pid)"
                )
            case .wouldDeny:
                gateLog.notice(
                    "GATEEVENT \(e.containerID, privacy: .public) session=\(who, privacy: .public) \(e.kind.rawValue, privacy: .public)\(op, privacy: .public) WOULD_DENY \(e.target, privacy: .public) comm=\(e.command, privacy: .public) pid=\(e.pid)"
                )
            case .observed:
                gateLog.debug(
                    "GATEEVENT \(e.containerID, privacy: .public) session=\(who, privacy: .public) \(e.kind.rawValue, privacy: .public)\(op, privacy: .public) \(e.target, privacy: .public) comm=\(e.command, privacy: .public) pid=\(e.pid)"
                )
            }
        }
        surfaceHydrangeaGateEventsInFeed(events)
        // A leased guest's events belong to the lease's owner, not to this Mac's trace (C5 §8.20).
        feedHydrangeaTrace(gateEvents: HydrangeaLeaseGuestTaps.shared.tap?.ingest(gateEvents: events) ?? events)
    }

    /// Hand a gate batch to the node's trace ingest (C3 §3.7) as `kernel` observations, one per
    /// container, plus a `deliverySink` loss for any batches the bounded sink shed since the last
    /// one. A nonisolated yield: nothing here waits on the node, and it is a no-op while the trace
    /// is off.
    ///
    /// Each record carries the kernel subject, the exec's cgroup, the container VM generation its
    /// `seq` belongs to, and the ring's cumulative drop counter (C3 A1), so the node can tell a VM
    /// restart from a redelivery, separate sessions that share a subject, and turn a jump in the
    /// counter into a `kernelRing` gap. A batch that spans two generations is two observations.
    func feedHydrangeaTrace(gateEvents events: [HydrangeaGateEvent]) {
        guard let trace = hydrangeaNode?.trace, trace.configuration.enabled else { return }
        var observations: [HydrangeaTraceObservation] = []
        let shed = HydrangeaGateTraceFeed.takeShed(total: hydrangeaGateDroppedEventCount)
        if shed > 0 {
            observations.append(.loss(
                sessionIDs: [], source: .kernel, reason: .deliverySink, count: shed,
                atMs: Self.hydrangeaTraceMs(now())))
        }
        observations += Self.hydrangeaTraceKernelObservations(events, fallbackNow: now())
        trace.ingest(observations)
    }

    // MARK: Engine observations (C3 E1)

    /// Install the engines' observation sink over `trace`: the container engine and the macOS VM
    /// engine report attributed execs and stops through it, as `kernel` and `environment`
    /// observations the node files under the exec's session. Called once per node creation
    /// (`AppStore+HydrangeaNode.swift`), so a re-created node replaces its predecessor's sink
    /// rather than adding a second one; the engines hold one sink each.
    ///
    /// The sink is installed whatever the trace's setting: with the trace off it reports
    /// `disabled` (``WorkspaceTraceSink/status``) and hands the node nothing. The kernel gate
    /// reports the exec of a gated container itself, so the engine copy is held back for those
    /// (`WorkspaceObservedExec.kernelReports`); what the engines add is the exec of an ungated
    /// container, the macOS VM's execs, and a stop's coverage change.
    ///
    /// The macOS VM engine gets the sink behind `VMGuestEndpointSecurityPump` (C4): a VM's first
    /// session declares its coverage (shell only, gate `es:absent`, until the guest has an Endpoint
    /// Security feed), and a leased VM's evidence goes to the lease's owner through the tap
    /// the serving delegate built. The container engine keeps the bare sink.
    @discardableResult
    func installHydrangeaTraceEngineSink(_ trace: HydrangeaNodeTrace) -> WorkspaceTraceSink {
        let sink = Self.replaceHydrangeaTraceEngineSink(over: trace)
        let containerEngine = containerManager?.engine
        #if os(macOS)
        let vmManager = macVMManager
        let worktrees = NucleicVMEndpointSecurity.Roots { [weak self] session in
            await self?.hydrangeaGateSessionInfo(session)?.worktree
        }
        // The tap the serving delegate made and installed; making another would replace it.
        let vmSink = vmManager.map { _ in
            NucleicVMEndpointSecurity.makePump(
                downstream: sink, roots: worktrees.closure, leaseTap: HydrangeaLeaseGuestTaps.shared.tap)
        }
        #endif
        Task {
            await containerEngine?.setObservationSink(sink)
            #if os(macOS)
            await vmManager?.setObservationSink(vmSink)
            #endif
        }
        return sink
    }

    /// The process's one engine sink, over `trace`: the previous one (a re-created node's) is
    /// closed, so an engine still holding it hands nothing to a node that is gone. The macOS VM
    /// pump over the previous sink is closed with it.
    static func replaceHydrangeaTraceEngineSink(over trace: HydrangeaNodeTrace) -> WorkspaceTraceSink {
        HydrangeaGateTraceFeed.engineSink?.close()
        NucleicVMEndpointSecurity.closeCurrentPump()
        let sink = WorkspaceTraceSink(port: trace)
        HydrangeaGateTraceFeed.engineSink = sink
        HydrangeaGateTraceFeed.engineSinkInstalls += 1
        return sink
    }

    // MARK: Broker credential reads (C3 A6)

    /// Route ``BrokerCredentialTap`` deliveries (a credential a broker served to a named session)
    /// into the trace as `brokerCredentialRead`. Installed once at gate activation; the node is read
    /// when a delivery arrives, since it may start after this, and with the trace off a delivery
    /// costs a hop and a flag check. Nothing here sees a credential value.
    func installHydrangeaTraceBrokerFeed() {
        BrokerCredentialTap.install { [weak self] sessionID, label, consumer, at in
            Task { @MainActor [weak self] in
                self?.feedHydrangeaTrace(
                    brokerCredentialRead: sessionID, label: label, consumer: consumer, at: at)
            }
        }
    }

    func feedHydrangeaTrace(
        brokerCredentialRead sessionID: SessionID, label: String, consumer: String, at: Date
    ) {
        guard let trace = hydrangeaNode?.trace, trace.configuration.enabled else { return }
        trace.ingest([Self.hydrangeaTraceBrokerObservation(
            sessionID: sessionID, label: label, consumer: consumer, at: at)])
    }

    nonisolated static func hydrangeaTraceBrokerObservation(
        sessionID: SessionID, label: String, consumer: String, at: Date
    ) -> HydrangeaTraceObservation {
        .brokerCredentialRead(
            sessionID: sessionID, label: label, consumer: consumer, atMs: hydrangeaTraceMs(at))
    }

    // MARK: Trace evidence (C3 A3)

    /// Whether the trace is recording, so the gate projects the extra roots and credential rules
    /// only then (they add ring traffic nothing else reads).
    private var hydrangeaTraceRecording: Bool { hydrangeaNode?.trace.configuration.enabled == true }

    /// Credential paths of a session's agent home, which the kernel reports reads of.
    func hydrangeaGateCredentialPaths(_ id: SessionID) async -> [String] {
        guard hydrangeaTraceRecording, let controller = await remoteController(for: id) else {
            return []
        }
        let transcript = await controller.snapshot.session.transcriptPath
        let sessionDir = (transcript as NSString).deletingLastPathComponent
        let home = GitWorktreeManager.canonical(
            (sessionDir as NSString).appendingPathComponent("claude-home"))
        return Self.hydrangeaGateCredentialPaths(home: home)
    }

    /// The credential files a session's agent home can hold, as guest paths. A private key's name
    /// is listed rather than `.ssh` whole, since the ssh client reads `.ssh/config` on every
    /// connection. The backend CLI's own login is listed too: its reads are the agent runtime's,
    /// which the trace's summaries leave out (C3 §2.5), while a tool's read of it is the point.
    nonisolated static func hydrangeaGateCredentialPaths(home: String) -> [String] {
        let relative = [
            ".credentials.json", ".claude/.credentials.json", ".codex/auth.json",
            GitHubCredentialProvisioner.credentialsFile, GitHubCredentialProvisioner.sshKeyFile,
            ".git-credentials", ".netrc", ".npmrc",
            ".aws/credentials", ".config/gh/hosts.yml", ".docker/config.json",
            ".ssh/id_rsa", ".ssh/id_ecdsa", ".ssh/id_ed25519",
        ]
        return relative.map { (home as NSString).appendingPathComponent($0) }
    }

    /// Writable shared mounts of a session container the kernel reports ordinary writes under.
    func hydrangeaGateSharedRoots(_ descriptor: HydrangeaGateContainerDescriptor) -> [String] {
        hydrangeaTraceRecording ? descriptor.writableMounts : []
    }

    /// The container's gate status or roots changed: one `environment` observation per member
    /// session. Remembered per (container, session), so the CLI's exec start can add its pid.
    func feedHydrangeaTrace(environmentChange change: HydrangeaGateEnvironmentChange) {
        // A leased guest reports its coverage to the lease's owner, whose trace asks for it
        // (C5 §8.20): the gate's view of the guest, with its roots classified for the lease's
        // owner and the checkout's guest path as the worktree.
        if let tap = HydrangeaLeaseGuestTaps.shared.tap,
            let hosted = tap.hostedWorkspace(container: change.logicalName)
        {
            let member = HydrangeaGateSessionInfo(
                sessionID: hosted.owner, lockIdentity: hosted.owner,
                worktree: hosted.guestWorktree, gitDir: nil, domain: nil)
            tap.ingest(
                environment: Self.hydrangeaTraceEnvironment(change, member: member, agentPid: nil),
                forContainer: change.logicalName)
            return
        }
        guard let trace = hydrangeaNode?.trace, trace.configuration.enabled else { return }
        let atMs = Self.hydrangeaTraceMs(now())
        var observations: [HydrangeaTraceObservation] = []
        for member in change.members {
            let key = HydrangeaGateTraceFeed.Key(container: change.logicalName, session: member.sessionID)
            let environment = Self.hydrangeaTraceEnvironment(
                change, member: member, agentPid: HydrangeaGateTraceFeed.environments[key]?.agentPid)
            HydrangeaGateTraceFeed.environments[key] = environment
            observations.append(.environment(
                sessionID: member.sessionID, environment: environment, atMs: atMs))
        }
        trace.ingest(observations)
    }

    /// The backend CLI of `sessionID` started as an exec in `container` (the logical name) with
    /// the guest pid `pid` (`LinuxProcess.pid`, the init-namespace tgid the kernel reports; C3 plan
    /// §2.5). Records it in an `environment` observation, so the node marks that process's kernel
    /// records `agentRuntime`. A no-op for a non-positive pid or while the trace is off. Called by
    /// the engine's session exec once the process has started.
    func feedHydrangeaTrace(agentExec sessionID: SessionID, container: String, pid: Int32) {
        guard pid > 0, let trace = hydrangeaNode?.trace, trace.configuration.enabled else { return }
        let key = HydrangeaGateTraceFeed.Key(container: container, session: sessionID)
        // A session the gate has not reported yet borrows what it last said about the container,
        // since the node keeps coverage per environment and `.unknown` would overwrite it.
        let last = HydrangeaGateTraceFeed.environments[key]
            ?? HydrangeaGateTraceFeed.environments.first { $0.key.container == container }?.value
        let environment = HydrangeaTraceEnvironment(
            environment: last?.environment ?? HydrangeaTraceEnvironmentRef(.container, id: container),
            coverage: last?.coverage ?? .unknown, gate: last?.gate ?? "",
            // Roots are per session (its own worktree), never borrowed from a neighbour.
            roots: HydrangeaGateTraceFeed.environments[key]?.roots ?? [],
            hostServices: last?.hostServices ?? [], agentPid: UInt32(pid))
        HydrangeaGateTraceFeed.environments[key] = environment
        trace.ingest([.environment(
            sessionID: sessionID, environment: environment, atMs: Self.hydrangeaTraceMs(now()))])
    }

    /// One member's view of a container's environment: the gate text, the coverage that gate
    /// state supports, and the roots classified for this member (its own worktree and git dir by
    /// name, everything else a shared mount).
    nonisolated static func hydrangeaTraceEnvironment(
        _ change: HydrangeaGateEnvironmentChange, member: HydrangeaGateSessionInfo, agentPid: UInt32?
    ) -> HydrangeaTraceEnvironment {
        var facets: Set<HydrangeaTraceCoverage.Facet> = []
        let gate: String
        if case .active = change.status {
            facets = [.processExec, .fileWrites, .network]
            // A scratch box has no hydrashell of its own.
            if !change.isScratch { facets.insert(.shellCommands) }
            if change.credentialRules > 0 { facets.insert(.credentialReads) }
            // Writes under a root the kernel cap left out were never reported.
            if !change.droppedRoots.isEmpty { facets.remove(.fileWrites) }
            gate = "gate: \(change.mode ?? "active")"
                + (change.droppedRoots.isEmpty ? "" : " (\(change.droppedRoots.count) roots over cap)")
        } else {
            if !change.isScratch { facets.insert(.shellCommands) }
            gate = change.status.description
        }
        let worktree = member.worktree.flatMap(HydrangeaGateProjection.normalizedAbsolute)
        let gitDir = member.gitDir.flatMap(HydrangeaGateProjection.normalizedAbsolute)
        let roots = change.roots.map { path -> HydrangeaTraceEnvironment.Root in
            if path == worktree { return .init(path: path, scope: .known(.worktree)) }
            if path == gitDir { return .init(path: path, scope: .known(.gitDir)) }
            return .init(path: path, scope: .known(.sharedMount))
        }
        return HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.container, id: change.logicalName),
            coverage: HydrangeaTraceCoverage(facets), gate: gate, roots: roots,
            agentPid: agentPid)
    }

    /// One `kernel` observation per (container, VM generation), in first-seen order.
    nonisolated static func hydrangeaTraceKernelObservations(
        _ events: [HydrangeaGateEvent], fallbackNow: Date
    ) -> [HydrangeaTraceObservation] {
        struct Key: Hashable { let container: String; let generation: String }
        var grouped: [Key: [HydrangeaGateEvent]] = [:]
        var order: [Key] = []
        for event in events {
            let key = Key(container: event.containerID, generation: event.generationID)
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(event)
        }
        return order.map { key -> HydrangeaTraceObservation in
            let batch = grouped[key] ?? []
            let records = batch.map { event in
                HydrangeaTraceKernelRecord(
                    seq: event.seq, subjectID: event.subjectID, cgroupID: event.cgroupID,
                    dropped: event.guestDropped, pid: event.pid,
                    type: hydrangeaTraceRecordType(event.kind),
                    action: event.verdict.rawValue,
                    aux: event.writeOperation?.rawValue ?? event.port ?? 0,
                    comm: event.command, path: event.target,
                    sessions: event.sessionID.map { [$0] } ?? [])
            }
            return .kernel(
                container: key.container, generation: key.generation, records: records,
                atMs: hydrangeaTraceMs(batch.last?.timestamp ?? fallbackNow))
        }
    }

    nonisolated static func hydrangeaTraceRecordType(
        _ kind: HydrangeaGateEvent.Kind
    ) -> HydrangeaTraceOpen<HydrangeaTraceKernelRecord.RecordType> {
        switch kind {
        case .exec: .known(.exec)
        case .write: .known(.write)
        case .credentialRead: .known(.read)
        case .connect: .known(.connect)
        case .mount: .known(.mount)
        case .unknown: .unknown("unknown")
        }
    }

    nonisolated static func hydrangeaTraceMs(_ date: Date) -> UInt64 {
        UInt64(max(0, (date.timeIntervalSince1970 * 1_000).rounded(.down)))
    }

    /// Surface gate events in the shell-viewer feed as `kernel` rows, beside what the shell
    /// observed. Bounded by the log's per-session ring and retention; events the gate couldn't
    /// attribute to a session stay in the diagnostic log only.
    func surfaceHydrangeaGateEventsInFeed(_ events: [HydrangeaGateEvent]) {
        hydrashellEvents.recordKernelGate(events: events)
    }

    /// Gate event batches shed because the app consumed them slower than the guests produced them
    /// (the sink is bounded; it drops rather than buffers).
    public nonisolated var hydrangeaGateDroppedEventCount: UInt64 {
        hydrangeaGateCoordinator?.sink.droppedEvents ?? 0
    }

    /// The `gate:` diagnostic of every attached container, keyed by logical name.
    public func hydrangeaGateStatuses() async -> [String: HydrangeaGateStatus] {
        await hydrangeaGateCoordinator?.statusByLogicalName() ?? [:]
    }

    // MARK: Providers

    /// What the gate projects for one session: its lock identity (the Orchestra supervisor for a
    /// worker), canonical worktree + git dir (identical guest paths), and lock domain. The git dir
    /// is the project's recorded common directory, `<canonical root>/.git`, the root being the
    /// first of `SessionController.vmShareRoots(for:)` (H3-D14), never what the worktree's
    /// agent-writable `.git` file names (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md,
    /// section 3.8).
    func hydrangeaGateSessionInfo(_ id: SessionID) async -> HydrangeaGateSessionInfo? {
        guard let controller = await remoteController(for: id) else { return nil }
        let session = await controller.snapshot.session
        let worktree = session.worktreePath.map { GitWorktreeManager.canonical($0) }
        let recordedRoot = SessionController.vmShareRoots(for: project(session.projectID)).first
        return HydrangeaGateSessionInfo(
            sessionID: id,
            lockIdentity: orchestraLockOwner(of: id) ?? id,
            worktree: worktree,
            gitDir: worktree == nil ? nil : recordedRoot.map { ($0 as NSString).appendingPathComponent(".git") },
            domain: hydrangeaGateLockDomain(for: session)?.ref)
    }

    /// Mirrors `AppStore.lockDomain(for:)` (private there): locks exist only in Nucleic Control
    /// projects, keyed by the session's root tree.
    private func hydrangeaGateLockDomain(for session: Session) -> LockDomain? {
        guard let project = project(session.projectID), project.isNucleicControlled else { return nil }
        if let root = session.rootRef { return LockDomain(root) }
        if let parent = session.parentRef { return LockDomain(parent) }
        return LockDomain(project.defaultBranch.value)
    }

    /// The session a `linux_container` scratch box belongs to, from the lowercased short id its
    /// name carries (`ContainerManager.agentContainerPrefix(for:)`).
    func hydrangeaGateScratchOwner(short: String) -> SessionID? {
        summaries.first { $0.id.short.lowercased() == short }?.id
    }
}

// MARK: - Leased guests' evidence (C5 §8.20)

/// The process's one ``LeaseGuestTraceTap``: the grantor's resolver names the guest each lease runs
/// in, and the gate tap above hands that guest's events and its `environment` to the lease's owner.
final class HydrangeaLeaseGuestTaps: @unchecked Sendable {
    static let shared = HydrangeaLeaseGuestTaps()
    private let lock = NSLock()
    private var current: LeaseGuestTraceTap?

    var tap: LeaseGuestTraceTap? { lock.withLock { current } }

    func install(_ tap: LeaseGuestTraceTap?) { lock.withLock { current = tap } }
}

@MainActor
extension AppStore {
    /// Makes the tap that carries a leased guest's gate events to `HydrangeaNode.noteLeaseTrace`
    /// (the lease's ring, then the owner's trace, B7's redo after a takeover) and installs it for
    /// the gate tap. The node is read when a batch is delivered: it does not exist yet when the
    /// serving delegate is built, and a re-created node is the one that holds the lease.
    func leaseGuestTraceTap() -> LeaseGuestTraceTap {
        let owner = hydrangeaOwnerDeviceIDProvider
        let tap = LeaseGuestTraceTap(
            host: { owner.value() ?? "" },
            sink: { [weak self] leaseID, events in
                guard let node = await self?.hydrangeaNode else { return false }
                return await node.noteLeaseTrace(leaseID: leaseID, events: events)
            })
        HydrangeaLeaseGuestTaps.shared.install(tap)
        return tap
    }
}
