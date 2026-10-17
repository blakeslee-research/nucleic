import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// Runs one evacuation plan through the existing 2PC (docs/AGENT_EVACUATION.md R5;
/// hydrangea/docs/HYDRANGEA_EVACUATION_B1_PLAN.md §3.4).
///
/// **Concurrency.** Moves run in parallel across refuges and one at a time on each: every refuge
/// has a queue, and at most one move per refuge is in flight. A refuge's queue starts in the
/// plan's order (unshipped work first, then the smallest payload).
///
/// **Refusals fall through.** A destination's refusal, or a refuge that has gone (it no longer
/// qualifies, or the move found it disconnected), sends the session to its next ranked refuge.
/// When every ranked refuge has refused or gone the session strands as `refusedEverywhere`,
/// keeping the last refusal's reason in its outcome. A source-side rejection strands at once
/// under the transfer engine's own reason, because no other refuge would change it.
///
/// **Holds.** A row with the `pipelineBusy` hold waits off-lane, polling, for up to 60 s, then
/// strands as `pipelineBusy`. It does not keep its refuge's lane busy while it waits.
///
/// **Cancelling** stops new moves from starting; queued rows end `cancelled`. A move already in
/// flight is never aborted: the engine finishes it or rolls it back (R5, never mid-commit).
struct HydrangeaEvacuationSweep: Sendable {
    /// What a run needs from the node, as closures so tests and the drill runner can stand in.
    struct Environment: Sendable {
        /// One move through the 2PC.
        var transfer: @Sendable (TransferRequest) async throws -> TransferResult
        /// Whether `refuge` still qualifies, asked right before each move to it.
        var refugeAvailable: @Sendable (String) async -> Bool
        /// Whether the session's post-turn pipeline is still running.
        var pipelineBusy: @Sendable (SessionID) async -> Bool
        var sleep: @Sendable (Duration) async throws -> Void
        var isCancelled: @Sendable () async -> Bool
        /// Each row's progress, as it happens, in order for that row.
        var progress: @Sendable (Progress) async -> Void
    }

    enum Progress: Sendable, Equatable {
        case moving(SessionID, refuge: String)
        case settled(SessionID, HydrangeaEvacuationOutcome)
    }

    static let pipelineWait: Duration = .seconds(60)
    static let pipelinePoll: Duration = .seconds(5)

    /// The transfer engine's reasons that belong to the session or its repository rather than to
    /// the destination: another refuge would reject the move the same way. (The shared-trunk
    /// reason is left out: the planner strands those sessions before any move.)
    static let sourceSideReasons: Set<TransferRejectReason> = [
        .notQuiescent, .nestedOrParent, .noWorktree, .shallowRepo, .partialClone, .lfsRepo,
        .submoduleRepo,
    ]

    let context: HydrangeaEvacuationContext
    let environment: Environment

    /// One movable row on its way: the refuges it has left to try, best first.
    struct Lane: Sendable {
        let sessionID: SessionID
        var refuges: [String]
        var lastRefusal: TransferRejectReason?
    }

    enum Attempt: Sendable, Equatable {
        case moved
        case movedAckPending
        case refused(TransferRejectReason)
        /// The refuge no longer qualifies, or vanished during the move before its tombstone.
        case gone
        case stranded(HydrangeaStrandReason)
    }

    private enum Step: Sendable {
        case pipeline(Lane, ready: Bool)
        case attempt(Lane, refuge: String, Attempt)
    }

    /// The per-refuge queues. A value type the run mutates between task completions.
    private struct Queues {
        var byRefuge: [String: [Lane]] = [:]
        /// First-seen order, so lanes start deterministically.
        var order: [String] = []
        var busy: Set<String> = []

        mutating func enqueue(_ lane: Lane) {
            guard let refuge = lane.refuges.first else { return }
            if byRefuge[refuge] == nil { order.append(refuge) }
            byRefuge[refuge, default: []].append(lane)
        }

        /// The next move for each idle refuge.
        mutating func launches() -> [(Lane, String)] {
            var result: [(Lane, String)] = []
            for refuge in order where !busy.contains(refuge) {
                guard var queue = byRefuge[refuge], !queue.isEmpty else { continue }
                result.append((queue.removeFirst(), refuge))
                byRefuge[refuge] = queue
                busy.insert(refuge)
            }
            return result
        }

        mutating func drain() -> [Lane] {
            let lanes = order.flatMap { byRefuge[$0] ?? [] }
            byRefuge.removeAll()
            return lanes
        }
    }

    /// Runs `plan`'s movable rows and returns each one's outcome. Stranded rows are the caller's.
    func run(_ plan: HydrangeaEvacuationPlan) async -> [SessionID: HydrangeaEvacuationOutcome] {
        var outcomes: [SessionID: HydrangeaEvacuationOutcome] = [:]
        var queues = Queues()
        let environment = self.environment

        await withTaskGroup(of: Step.self) { group in
            for row in plan.movable {
                let lane = Lane(sessionID: row.sessionID, refuges: row.refuges)
                if row.holds.contains(.pipelineBusy) {
                    group.addTask { .pipeline(lane, ready: await Self.waitForPipeline(lane, environment)) }
                } else {
                    queues.enqueue(lane)
                }
            }

            while true {
                if await environment.isCancelled() {
                    for lane in queues.drain() {
                        outcomes[lane.sessionID] = .cancelled
                        await environment.progress(.settled(lane.sessionID, .cancelled))
                    }
                } else {
                    for (lane, refuge) in queues.launches() {
                        group.addTask { [self] in
                            .attempt(lane, refuge: refuge, await attempt(lane, on: refuge))
                        }
                    }
                }
                guard let step = await group.next() else { break }

                var settled: HydrangeaEvacuationOutcome?
                var lane: Lane
                switch step {
                case .pipeline(let waited, let ready):
                    lane = waited
                    if !ready {
                        settled = .stranded(.pipelineBusy)
                    } else if await environment.isCancelled() {
                        settled = .cancelled
                    } else {
                        queues.enqueue(lane)
                    }
                case .attempt(let tried, let refuge, let attempt):
                    lane = tried
                    queues.busy.remove(refuge)
                    switch attempt {
                    case .moved: settled = .moved(refuge: refuge)
                    case .movedAckPending: settled = .movedAckPending(refuge: refuge)
                    case .stranded(let reason): settled = .stranded(reason)
                    case .refused, .gone:
                        if case .refused(let reason) = attempt { lane.lastRefusal = reason }
                        lane.refuges.removeAll { $0 == refuge }
                        if lane.refuges.isEmpty {
                            settled = lane.lastRefusal.map { .refused(reason: $0) }
                                ?? .stranded(.refusedEverywhere)
                        } else {
                            queues.enqueue(lane)
                        }
                    }
                }
                if let settled {
                    outcomes[lane.sessionID] = settled
                    await environment.progress(.settled(lane.sessionID, settled))
                }
            }
        }
        return outcomes
    }

    /// One move of `lane`'s session to `refuge`.
    func attempt(_ lane: Lane, on refuge: String) async -> Attempt {
        guard await environment.refugeAvailable(refuge) else { return .gone }
        await environment.progress(.moving(lane.sessionID, refuge: refuge))
        do {
            let result = try await environment.transfer(TransferRequest(
                sessionID: lane.sessionID, destinationDeviceID: refuge, evacuation: context))
            switch result {
            case .committed: return .moved
            case .committedButUnconfirmed: return .movedAckPending
            }
        } catch let error as SessionTransferError {
            return Self.classify(error)
        } catch {
            return .stranded(.transferFailed)
        }
    }

    static func classify(_ error: SessionTransferError) -> Attempt {
        switch error {
        case .committedButUnconfirmed:
            // Durably moved; recovery owes only the final acknowledgement (R5).
            return .movedAckPending
        case .rejected(let reason, _):
            return sourceSideReasons.contains(reason)
                ? .stranded(HydrangeaStrandReason(reason)) : .refused(reason)
        case .disconnected:
            return .gone
        case .alreadyTransferring:
            return .stranded(.inFlight)
        case .unavailable, .unexpectedReply:
            return .stranded(.transferFailed)
        }
    }

    /// Polls the pipeline until it is idle, for at most `pipelineWait`. A cancel ends the wait
    /// early; the run then marks the row cancelled.
    static func waitForPipeline(_ lane: Lane, _ environment: Environment) async -> Bool {
        var waited: Duration = .zero
        while await environment.pipelineBusy(lane.sessionID) {
            if await environment.isCancelled() { return true }
            guard waited < pipelineWait else { return false }
            do { try await environment.sleep(pipelinePoll) } catch { return false }
            waited += pipelinePoll
        }
        return true
    }
}

/// Fans each run's progress out to every `HydrangeaNode.evacuationEvents` subscriber. Each read
/// of `evacuationEvents` is a new subscription that sees what happens from then on.
final class HydrangeaEvacuationEventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<HydrangeaEvacuationEvent>.Continuation] = [:]

    func subscribe() -> AsyncStream<HydrangeaEvacuationEvent> {
        let (stream, continuation) = AsyncStream<HydrangeaEvacuationEvent>.makeStream()
        let id = UUID()
        lock.withLock { subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ event: HydrangeaEvacuationEvent) {
        let current = lock.withLock { Array(subscribers.values) }
        for continuation in current { continuation.yield(event) }
    }
}
