import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// Moves carry the trace head (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.9, N6).
///
/// **Source.** Inside the source lease, after any step handoff has paused the agent and before the
/// tombstone, ``handoffHead(sessionID:timeout:)`` seals the session's open segment and answers the
/// chain head, which rides on `TransferOffer.traceHead`. It is bounded: past `timeout` (or on any
/// failure) it answers nil and the move goes ahead without a head, so a slow seal can never hold
/// the two-phase commit past its own deadline.
///
/// **Destination.** When the move commits, ``adoptTransferredHead(_:sessionID:)`` records the head.
/// The next time the node opens the session, under the generation the move raised, the producer's
/// first manifest names that head as its parent (no `ownerChange` gap: the source sealed the head
/// after the agent paused, so nothing after it is missing) and the parent is fetched lazily. A
/// destination that never hears of a head, because the source sent none, an older source built the
/// offer, or this node does not trace, simply starts or continues its own chain, with the usual
/// `ownerChange` gap when it holds an older head.
extension HydrangeaNodeTrace {
    private enum HandoffOutcome: Sendable {
        case sealed(HydrangeaHead?)
        case timedOut
    }

    /// The chain head to put on a transfer offer for `sessionID`, after sealing what is open.
    /// Nil when the session has no trace here, the seal failed, or `timeout` elapsed.
    public func handoffHead(
        sessionID: SessionID, timeout: Duration = .seconds(3)
    ) async -> HydrangeaHead? {
        guard let projectUUID = await projectHolding(sessionID) else { return nil }
        guard let producer, await producer.openSessions()[sessionID] != nil else {
            // Not producing here (a replica, or a node that does not trace): the head held is all
            // there is, and it is already sealed.
            return await store.head(projectUUID: projectUUID, sessionID: sessionID)
        }
        let sleep = dependencies.sleep
        let outcome = await withTaskGroup(of: HandoffOutcome.self) { group in
            group.addTask {
                .sealed(await Self.sealForHandoff(producer, projectUUID: projectUUID, sessionID: sessionID))
            }
            group.addTask {
                try? await sleep(timeout)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        if case .sealed(let head) = outcome { return head }
        return nil
    }

    /// Seals until nothing is pending (another seal may be in flight) and answers the chain head.
    private static func sealForHandoff(
        _ producer: HydrangeaTraceProducer, projectUUID: UUID, sessionID: SessionID
    ) async -> HydrangeaHead? {
        while !Task.isCancelled {
            do {
                if let head = try await producer.quiesce(sessionID: sessionID) { return head }
            } catch {
                return nil
            }
            if await producer.pending(sessionID: sessionID).isEmpty {
                return await producer.store.head(projectUUID: projectUUID, sessionID: sessionID)
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// Records the head a committed move carried, for the producer to chain onto when it next opens
    /// the session. Ignored unless it is a `trace` head for `sessionID`.
    public func adoptTransferredHead(_ head: HydrangeaHead, sessionID: SessionID) {
        guard head.key.stream == .trace, head.key.sessionID == sessionID.rawValue else { return }
        if let held = adoptedHeads[sessionID],
            (held.ownerGeneration, held.snapshotSeq) >= (head.ownerGeneration, head.snapshotSeq)
        {
            return
        }
        // Bounded: a head for a session this host never opens must not accumulate.
        if adoptedHeads.count >= 64,
            let drop = adoptedHeads.keys.min(by: { $0.rawValue < $1.rawValue })
        {
            adoptedHeads[drop] = nil
        }
        adoptedHeads[sessionID] = head
    }
}
