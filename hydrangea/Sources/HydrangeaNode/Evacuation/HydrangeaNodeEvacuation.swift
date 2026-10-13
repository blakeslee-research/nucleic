import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

// The node's evacuation API (docs/AGENT_EVACUATION.md R5, R11, R14;
// hydrangea/docs/HYDRANGEA_EVACUATION_B1_PLAN.md §3): the plan, the run, cancel, and progress.
//
// B3 hooks, not B1's: the departure notice on presence (`willBeginEvacuationRun`) and the lock
// authority handover for each moved session (`didMoveEvacuee`) are named below and do nothing yet.

/// The node's evacuation state, held on the actor.
struct HydrangeaNodeEvacuationState: Sendable {
    /// The run in progress; at most one (single-flight).
    var runningID: HydrangeaEvacuationID?
    var cancelRequested = false
    /// The user's preferred refuges (R6's first preference), from the
    /// `nucleic.evacuation.preferredRefugeHostIDs` setting the host persists.
    var preferredRefugeHostIDs: [String] = []
    /// Built on first use from the durability store root.
    var ledger: (any HydrangeaEvacuationLedgerStore)?
}

public extension HydrangeaNode {
    /// What an evacuation of `request.scope` would do right now: one row per candidate, the
    /// movable ones with their ranked refuges in the order they would move, then the stranded
    /// ones with their reasons. Empty without an evacuation delegate.
    func evacuationPlan(_ request: HydrangeaEvacuationRequest) async -> HydrangeaEvacuationPlan {
        let id = request.plan?.id ?? HydrangeaEvacuationID.generate()
        guard let delegate = delegates.evacuation else {
            return HydrangeaEvacuationPlan(id: id, rows: [])
        }
        return await freshPlan(id: id, request: request, delegate: delegate)
    }

    /// Runs an explicit evacuation (R5) and returns once every row has its outcome.
    ///
    /// - With `request.plan`, the run executes exactly the previewed plan, after checking each
    ///   row against a fresh one: a row that would strand now strands, and each row keeps only
    ///   the refuges that still qualify. Sessions the preview did not list are left alone.
    /// - Each move goes through the transfer engine's 2PC with an evacuation context on the
    ///   request, so the refuge knows why the session arrived (R7, R16).
    /// - Progress is recorded in the ledger before and after each move, and reported on
    ///   `evacuationEvents` and as `Event.evacuation`.
    /// - The delegate hears `evacuationDidFinish` once, with the totals.
    ///
    /// Throws `unavailable` without an evacuation delegate, `unsupportedUrgency` for anything but
    /// `explicit` (B3 runs the others), and `alreadyRunning` while another run is in progress.
    @discardableResult
    func evacuate(_ request: HydrangeaEvacuationRequest) async throws -> HydrangeaEvacuationRun {
        guard let delegate = delegates.evacuation else { throw HydrangeaEvacuationError.unavailable }
        guard request.urgency == .explicit else {
            throw HydrangeaEvacuationError.unsupportedUrgency(request.urgency)
        }
        if let running = evacuation.runningID {
            throw HydrangeaEvacuationError.alreadyRunning(running)
        }
        let id = request.plan?.id ?? HydrangeaEvacuationID.generate()
        // Claimed before the first suspension, so a second caller sees it.
        evacuation.runningID = id
        evacuation.cancelRequested = false
        defer {
            evacuation.runningID = nil
            evacuation.cancelRequested = false
        }

        let ledger = await evacuationLedgerStore()
        let plan = await executablePlan(id: id, request: request, delegate: delegate)
        let movable = Set(plan.movable.map(\.sessionID))
        // One writer per session (R5): the rebalancer skips these while the run holds them.
        let reserved = movable.subtracting(rebalancingSessions)
        rebalancingSessions.formUnion(reserved)
        defer { rebalancingSessions.subtract(reserved) }

        var run = HydrangeaEvacuationRun(
            id: id, request: request, startedAt: serverDependencies.clock.now(), plan: plan)
        let started = run
        await ledger.update { HydrangeaEvacuationLedger.begin(&$0, run: started, plan: plan) }
        emitEvacuation(.started(plan))
        for row in plan.stranded {
            guard let reason = row.stranded else { continue }
            run.outcomes[row.sessionID] = .stranded(reason)
            emitEvacuation(.stranded(sessionID: row.sessionID, reason: reason))
        }
        await willBeginEvacuationRun(plan)

        let sweep = HydrangeaEvacuationSweep(
            context: HydrangeaEvacuationContext(
                evacuationID: id, reason: HydrangeaDepartureReason(rawValue: request.reason.rawValue),
                sourceHostName: configuration.hostName),
            environment: evacuationSweepEnvironment(id: id, delegate: delegate, ledger: ledger))
        let moved = await sweep.run(plan)
        run.outcomes.merge(moved) { _, new in new }
        run.finishedAt = serverDependencies.clock.now()
        run.cancelled = evacuation.cancelRequested

        let finished = run
        await ledger.update { HydrangeaEvacuationLedger.finish(&$0, run: finished) }
        emitEvacuation(.finished(run))
        await delegate.evacuationDidFinish(run)
        return run
    }

    /// Stops `id` from starting new moves. Moves in flight finish or roll back; nothing is left
    /// half-moved. A no-op unless `id` is the run in progress.
    func cancelEvacuation(_ id: HydrangeaEvacuationID) async {
        guard evacuation.runningID == id, !evacuation.cancelRequested else { return }
        evacuation.cancelRequested = true
        emitEvacuation(.cancelled(id))
    }

    /// The run in progress, if any.
    var activeEvacuationID: HydrangeaEvacuationID? { evacuation.runningID }

    /// Each run's progress from now on. Every read is a new subscription.
    nonisolated var evacuationEvents: AsyncStream<HydrangeaEvacuationEvent> {
        evacuationEventHub.subscribe()
    }

    /// The last runs, oldest first, for diagnostics. A run left unfinished by an earlier process
    /// reads as interrupted.
    func evacuationLedger() async -> HydrangeaEvacuationLedgerDocument {
        await evacuationLedgerStore().load()
    }

    /// The user's preferred refuges (R6), which the host persists under
    /// `HydrangeaNodeSettings.preferredRefugeHostIDsKey` and hands in at start and on change.
    func setPreferredRefugeHostIDs(_ hostIDs: [String]) {
        evacuation.preferredRefugeHostIDs = hostIDs
    }
}

extension HydrangeaNode {
    typealias EvacuationTransferOperation = @Sendable (
        HydrangeaNode, TransferRequest
    ) async throws -> TransferResult
    typealias EvacuationRefugeSource = @Sendable (HydrangeaNode) async -> [MeshDispatchScorer.Candidate]

    /// The seam over each move's final transfer edge, mirroring `rebalanceTransferOperation`.
    /// Production calls the real transfer engine; tests and the drill runner put a fake 2PC here.
    @TaskLocal static var evacuationTransferOperation: EvacuationTransferOperation = {
        node, request in
        try await node.transferSession(request)
    }

    /// Where refuges come from. Nil, in production, is the node's own folded presence; the drill
    /// runner supplies its fake mesh's.
    @TaskLocal static var evacuationRefugeSource: EvacuationRefugeSource?

    /// The user's preferred refuges (R6's first preference).
    var preferredRefugeHostIDs: [String] { evacuation.preferredRefugeHostIDs }

    func evacuationRefuges() async -> [MeshDispatchScorer.Candidate] {
        if let source = Self.evacuationRefugeSource { return await source(self) }
        return dispatchCandidates()
    }

    /// The planner's answer for the current candidates and refuges. A session with a move still
    /// in progress (a rebalance in flight, or a transfer journal row that recovery owns) is
    /// stranded as `inFlight` before planning, so it never takes a refuge's planned capacity.
    func freshPlan(
        id: HydrangeaEvacuationID, request: HydrangeaEvacuationRequest,
        delegate: any HydrangeaEvacuationDelegate
    ) async -> HydrangeaEvacuationPlan {
        var candidates: [HydrangeaEvacuationCandidate] = []
        var inFlight: [HydrangeaEvacuationPlan.Row] = []
        for candidate in await delegate.evacuationCandidates(scope: request.scope)
        where request.scope.contains(candidate.sessionID) {
            let journal = try? await serverDependencies.transferPersistence.activeTransfer(
                sessionID: candidate.sessionID)
            if journal != nil || rebalancingSessions.contains(candidate.sessionID) {
                inFlight.append(.init(sessionID: candidate.sessionID, stranded: .inFlight))
            } else {
                candidates.append(candidate)
            }
        }
        let plan = HydrangeaEvacuationPlanner.plan(
            id: id, request: request, candidates: candidates, refuges: await evacuationRefuges(),
            selfHostID: serverDependencies.ownerDeviceIDProvider.value(),
            preferredRefugeHostIDs: preferredRefugeHostIDs)
        return HydrangeaEvacuationPlan(id: id, rows: plan.rows + inFlight)
    }

    /// The plan a run executes: the fresh plan, or the previewed one checked against it.
    func executablePlan(
        id: HydrangeaEvacuationID, request: HydrangeaEvacuationRequest,
        delegate: any HydrangeaEvacuationDelegate
    ) async -> HydrangeaEvacuationPlan {
        let fresh = await freshPlan(id: id, request: request, delegate: delegate)
        guard let previewed = request.plan else { return fresh }
        let now = Dictionary(fresh.rows.map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a })
        var movable: [HydrangeaEvacuationPlan.Row] = []
        var stranded: [HydrangeaEvacuationPlan.Row] = []
        for row in previewed.rows {
            // A session that is no longer a candidate here (it moved, or was archived) is gone
            // from the run; one the preview stranded stays stranded.
            guard let current = now[row.sessionID] else { continue }
            if let reason = row.stranded ?? current.stranded {
                stranded.append(.init(sessionID: row.sessionID, stranded: reason))
                continue
            }
            let refuges = row.refuges.filter(current.refuges.contains)
            if refuges.isEmpty {
                stranded.append(.init(sessionID: row.sessionID, stranded: .noRefuge))
            } else {
                movable.append(.init(
                    sessionID: row.sessionID, refuges: refuges, holds: current.holds))
            }
        }
        return HydrangeaEvacuationPlan(id: id, rows: movable + stranded)
    }

    func evacuationSweepEnvironment(
        id: HydrangeaEvacuationID, delegate: any HydrangeaEvacuationDelegate,
        ledger: any HydrangeaEvacuationLedgerStore
    ) -> HydrangeaEvacuationSweep.Environment {
        let operation = Self.evacuationTransferOperation
        let clock = serverDependencies.clock
        return HydrangeaEvacuationSweep.Environment(
            transfer: { [weak self] request in
                guard let self else { throw SessionTransferError.unavailable("The node stopped.") }
                return try await operation(self, request)
            },
            refugeAvailable: { [weak self] refuge in
                guard let self else { return false }
                return await self.evacuationRefuges().contains {
                    $0.hostID == refuge && $0.live && $0.canReceiveSessionTransfer
                }
            },
            pipelineBusy: { sessionID in
                await delegate.evacuationCandidates(scope: .sessions([sessionID]))
                    .first { $0.sessionID == sessionID }?.postTurnPipelineBusy ?? false
            },
            sleep: clock.sleep,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return await self.evacuationCancelRequested(id)
            },
            progress: { [weak self] progress in
                await self?.recordEvacuationProgress(progress, run: id, ledger: ledger)
            })
    }

    func evacuationCancelRequested(_ id: HydrangeaEvacuationID) -> Bool {
        evacuation.runningID == id && evacuation.cancelRequested
    }

    func recordEvacuationProgress(
        _ progress: HydrangeaEvacuationSweep.Progress, run id: HydrangeaEvacuationID,
        ledger: any HydrangeaEvacuationLedgerStore
    ) async {
        switch progress {
        case .moving(let sessionID, let refuge):
            // Recorded before the move starts, so a relaunch finds the row in flight (R14).
            await ledger.update {
                HydrangeaEvacuationLedger.moving(&$0, run: id, session: sessionID, refuge: refuge)
            }
            emitEvacuation(.moving(sessionID: sessionID, refuge: refuge))
        case .settled(let sessionID, let outcome):
            await ledger.update {
                HydrangeaEvacuationLedger.settle(&$0, run: id, session: sessionID, outcome: outcome)
            }
            switch outcome {
            case .moved(let refuge), .movedAckPending(let refuge):
                await didMoveEvacuee(sessionID, to: refuge)
                emitEvacuation(.moved(sessionID: sessionID, outcome: outcome))
            case .refused:
                emitEvacuation(.stranded(sessionID: sessionID, reason: .refusedEverywhere))
            case .stranded(let reason):
                emitEvacuation(.stranded(sessionID: sessionID, reason: reason))
            case .cancelled:
                emitEvacuation(.stranded(sessionID: sessionID, reason: .cancelled))
            }
        }
    }

    func emitEvacuation(_ event: HydrangeaEvacuationEvent) {
        evacuationEventHub.yield(event)
        eventsContinuation.yield(.evacuation(event))
    }

    /// The ledger store, built on first use. The first use in a process marks a run an earlier
    /// process left unfinished as interrupted (R14).
    func evacuationLedgerStore() async -> any HydrangeaEvacuationLedgerStore {
        if let ledger = evacuation.ledger { return ledger }
        let ledger = FileHydrangeaEvacuationLedgerStore(
            durabilityStoreRoot: configuration.durabilityStoreRoot)
        evacuation.ledger = ledger
        await ledger.update { HydrangeaEvacuationLedger.markInterrupted(&$0) }
        return ledger
    }

    /// Uses `store` for the ledger instead of the file under the durability store root, and
    /// marks a run left unfinished in it as interrupted, as a relaunch would.
    func installEvacuationLedger(_ store: any HydrangeaEvacuationLedgerStore) async {
        evacuation.ledger = store
        await store.update { HydrangeaEvacuationLedger.markInterrupted(&$0) }
    }

    // MARK: B3 hooks

    /// B3: publish the departure notice on presence before the first move. Nothing in B1.
    func willBeginEvacuationRun(_ plan: HydrangeaEvacuationPlan) async {}

    /// B3: hand the session's lock authority to its refuge once it has landed. Nothing in B1.
    func didMoveEvacuee(_ sessionID: SessionID, to refuge: String) async {}
}
