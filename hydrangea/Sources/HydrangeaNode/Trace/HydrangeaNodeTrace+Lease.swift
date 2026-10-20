import Foundation
import HydrangeaProtocol
import HydrangeaTrace

// The owner's side of a lease's trace ring (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.8,
// §8.16): events a leased guest produced on the grantor arrive on the lease channel, and the lease's
// owner records them in its own trace for the session, under its own fence generation.

/// What ``HydrangeaNodeTrace/ingestLeaseTrace(sessionID:ownerGeneration:events:)`` did with a batch.
public enum HydrangeaLeaseTraceIngest: Sendable, Equatable {
    /// Why the events were not taken. Nothing was recorded; the grantor keeps them and sends them
    /// again (a stale generation is the exception: those events belong to a superseded owner and
    /// the lease that adopts the guest receives them).
    public enum Refusal: Sendable, Equatable {
        /// The batch belongs to an owner generation below this host's for the session: a
        /// superseded owner's lease (the fence).
        case staleGeneration(batch: UInt64, current: UInt64)
        /// The batch names a generation this host's trace has not opened yet (its context
        /// refreshes on a timer): try again.
        case generationNotOpen(batch: UInt64, current: UInt64)
        /// This host does not own the session (or cannot produce a trace for it yet).
        case notOwned
        /// The session's chain cannot be read here (no project key yet), so the events cannot be
        /// placed on its step clock.
        case unreadable
    }

    /// The events are in the session's trace, on the owner's chain under its generation.
    case recorded(Int)
    /// This host's trace is off: nothing is recorded, and the events are done with (the grantor
    /// may discard them, as with any observation a disabled trace is handed).
    case discarded
    case refused(Refusal)

    /// Whether the grantor may discard the events.
    public var isSettled: Bool {
        switch self {
        case .recorded, .discarded: true
        case .refused: false
        }
    }
}

extension HydrangeaNodeTrace {
    /// Records `events`, a lease's trace as the grantor numbered them, as this host's own events for
    /// `sessionID`. They are filed under the session's current owner generation and sequence (the
    /// producer assigns both), keep the grantor's host and environment attribution, and are placed
    /// on the session's step clock *by when they happened*, not by when they arrived: the clock
    /// state at the event's `atMs` is rebuilt from the agent events already in the session's trace
    /// (including a followed owner's tail), so a batch that arrives late, or to a new owner after a
    /// takeover, still lands in the step that was open.
    ///
    /// The fence: `ownerGeneration` is the lease's. A batch below the generation this host
    /// produces the session under is refused as stale and recorded nowhere, however it arrived.
    public func ingestLeaseTrace(
        sessionID: SessionID, ownerGeneration: UInt64?, events: [HydrangeaTraceEvent]
    ) async -> HydrangeaLeaseTraceIngest {
        guard configuration.enabled else { return .discarded }
        guard !events.isEmpty else { return .recorded(0) }
        guard let producer = await open(sessionID),
            let generation = await producer.openSessions()[sessionID],
            await !producer.isSuperseded(sessionID: sessionID)
        else { return .refused(.notOwned) }
        if let batch = ownerGeneration {
            if batch < generation {
                return .refused(.staleGeneration(batch: batch, current: generation))
            }
            if batch > generation {
                return .refused(.generationNotOpen(batch: batch, current: generation))
            }
        }
        let chain: [HydrangeaTraceEvent]
        do { chain = try await snapshot(sessionID: sessionID).events } catch {
            return .refused(.unreadable)
        }
        let placed = HydrangeaLeaseTracePlacement(chain: chain)
            .place(atMs: events.map(\.atMs))
        var rewritten: [HydrangeaTraceEvent] = []
        rewritten.reserveCapacity(events.count)
        for (event, spot) in zip(events, placed) {
            rewritten.append(
                HydrangeaTraceEvent(
                    seq: 0, generation: 0, atMs: event.atMs, sessionID: sessionID,
                    attribution: event.attribution.with(turn: spot.turn, step: spot.step),
                    body: event.body))
        }
        do {
            let recorded = try await producer.record(rewritten, sessionID: sessionID)
            publish(recorded, sessionID: sessionID)
            if !recorded.isEmpty { recordedHook.note(sessionID) }
            return .recorded(recorded.count)
        } catch {
            // Superseded between the check and the record, or the journal failed: nothing was
            // recorded, and the grantor keeps the events.
            return .refused(.notOwned)
        }
    }
}

/// Where the session's step clock stood at a given moment, rebuilt from the agent events already
/// in its trace. The live clock places an event by the steps open when it *arrives*; a lease's
/// trace arrives some time after it happened (and, after a takeover, to a clock that never saw the
/// step), so each event is placed by the clock as of its own `atMs`: the recorded agent signals up
/// to that time are replayed on a fresh `HydrangeaTraceStepClock`, and its window rules (one open
/// step, several, the late grace, between steps, outside a turn) answer.
///
/// Both clocks are wall clocks of different hosts, so an event within the hosts' skew of a step
/// boundary can land on the neighbouring step. A synchronized mesh keeps that to milliseconds.
struct HydrangeaLeaseTracePlacement {
    private let agent: [HydrangeaTraceEvent]

    init(chain: [HydrangeaTraceEvent]) {
        agent = chain.filter {
            if case .agentStep = $0.body { return true }
            return false
        }.sorted { ($0.atMs, $0.cursor) < ($1.atMs, $1.cursor) }
    }

    /// The placement of an event at each of `times`, in the order given.
    func place(atMs times: [UInt64]) -> [(turn: Int?, step: HydrangeaTraceStepRef)] {
        var results = [(turn: Int?, step: HydrangeaTraceStepRef)?](repeating: nil, count: times.count)
        var clock = HydrangeaTraceStepClock()
        var cursor = 0
        for index in times.indices.sorted(by: { times[$0] < times[$1] }) {
            let target = times[index]
            while cursor < agent.count, agent[cursor].atMs <= target {
                if let signal = Self.signal(for: agent[cursor]) {
                    _ = clock.apply(signal, atMs: agent[cursor].atMs)
                }
                cursor += 1
            }
            results[index] = clock.window(atMs: target)
        }
        return results.map { $0! }
    }

    /// The agent signal a recorded `agentStep` event came from.
    private static func signal(for event: HydrangeaTraceEvent) -> HydrangeaTraceAgentSignal? {
        guard case .agentStep(let step) = event.body, let phase = step.phase.known else { return nil }
        switch phase {
        case .turnStarted:
            return event.attribution.turn.map { .turnStarted(turnIndex: $0) } ?? .runStarted
        case .stepStarted:
            guard let index = step.stepIndex else { return nil }
            return .stepStarted(StepStarted(
                stepIndex: index, toolCallID: step.toolCallID, toolName: step.toolName))
        case .stepCompleted:
            guard let index = step.stepIndex else { return nil }
            return .stepCompleted(StepCompleted(
                stepIndex: index, toolCallID: step.toolCallID, toolName: step.toolName,
                durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
        case .toolCall:
            guard let callID = step.toolCallID else { return nil }
            return .toolCallStarted(toolCallID: callID, toolName: step.toolName)
        case .toolResult:
            guard let callID = step.toolCallID else { return nil }
            return .toolResult(toolCallID: callID, isError: step.isError ?? false)
        case .paused:
            return .paused
        case .turnEnded:
            return .turnCompleted
        }
    }
}
