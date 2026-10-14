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

    static func takeShed(total: UInt64) -> UInt64 {
        defer { lastShed = total }
        return total > lastShed ? total - lastShed : 0
    }
}

/// Kernel gate G3 (docs/HYDRANGEAOS_KERNEL_GATE.md): the app's side of `HydrangeaGateCoordinator`.
/// Lock events flow in through ``hydrangeaGateLockStateChanged(_:_:)`` (chained off the lock
/// manager's single event handler in `activateMergeQueue`); gate events flow out through
/// ``hydrangeaGateEventsDidArrive(_:)``.
@MainActor
extension AppStore {
    /// Wire the coordinator to this store: the lock table and session facts it projects, and the
    /// one consumer of its event sink. Called once from `activateConflictArbitration()`.
    func activateHydrangeaGate() async {
        let coordinator = HydrangeaGateCoordinator.shared
        let lockManager = self.lockManager
        await coordinator.install(HydrangeaGateProviders(
            lockState: {
                await lockManager.rawState().holds.map {
                    HydrangeaGateLockHold(holder: $0.session, domain: $0.domain.ref, path: $0.path)
                }
            },
            session: { [weak self] sid in await self?.hydrangeaGateSessionInfo(sid) },
            scratchOwner: { [weak self] short in await self?.hydrangeaGateScratchOwner(short: short) }))
        guard await coordinator.claimEventConsumer() else { return }
        let stream = coordinator.sink.stream
        Task { [weak self] in
            for await batch in stream {
                guard let self else { return }
                self.hydrangeaGateEventsDidArrive(batch)
            }
        }
    }

    /// A lock was granted or released: re-project every container's gate policy (debounced in the
    /// coordinator). Queueing changes no holder, so it doesn't re-push.
    func hydrangeaGateLockStateChanged(_ sessionID: SessionID, _ event: LockEvent) async {
        if case .waiting = event { return }
        await HydrangeaGateCoordinator.shared.lockStateChanged()
    }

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
        feedHydrangeaTrace(gateEvents: events)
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
        HydrangeaGateCoordinator.shared.sink.droppedEvents
    }

    /// The `gate:` diagnostic of every attached container, keyed by logical name.
    public func hydrangeaGateStatuses() async -> [String: HydrangeaGateStatus] {
        await HydrangeaGateCoordinator.shared.statusByLogicalName()
    }

    // MARK: Providers

    /// What the gate projects for one session: its lock identity (the Orchestra supervisor for a
    /// worker), canonical worktree + git dir (identical guest paths), and lock domain.
    func hydrangeaGateSessionInfo(_ id: SessionID) async -> HydrangeaGateSessionInfo? {
        guard let controller = await remoteController(for: id) else { return nil }
        let session = await controller.snapshot.session
        let worktree = session.worktreePath.map { GitWorktreeManager.canonical($0) }
        return HydrangeaGateSessionInfo(
            sessionID: id,
            lockIdentity: orchestraLockOwner(of: id) ?? id,
            worktree: worktree,
            gitDir: worktree.flatMap { GitDirResolver.commonDir(forWorktree: $0) },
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
