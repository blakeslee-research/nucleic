import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// The node's handle on itself for the trace's head announcements: the trace is built inside the
/// node's initializer, before `self` may be captured, and is pointed back at the node once it is.
final class HydrangeaNodeTraceAnnouncer: @unchecked Sendable {
    private let lock = NSLock()
    private weak var node: HydrangeaNode?

    func bind(_ node: HydrangeaNode) { lock.withLock { self.node = node } }

    func announce(_ head: HydrangeaHead) async {
        let node = lock.withLock { self.node }
        await node?.broadcastTraceHead(head)
    }
}

/// The transfer engine's hooks into the trace (N6). The engine is built before the trace, so its
/// closures hold this bridge, which is pointed at the trace once the node has built it.
final class HydrangeaNodeTraceTransferBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var trace: HydrangeaNodeTrace?

    func bind(_ trace: HydrangeaNodeTrace) { lock.withLock { self.trace = trace } }

    /// The head to put on a transfer offer: nil when unbound or the seal failed or ran long.
    func handoff(sessionID: SessionID) async -> HydrangeaHead? {
        guard let trace = lock.withLock({ self.trace }) else { return nil }
        return await trace.handoffHead(sessionID: sessionID)
    }

    func adopt(_ head: HydrangeaHead, sessionID: SessionID) async {
        guard let trace = lock.withLock({ self.trace }) else { return }
        await trace.adoptTransferredHead(head, sessionID: sessionID)
    }
}

extension HydrangeaNode {
    /// Pushes a trace head this host sealed to connected peers (every connection drops it for a peer
    /// without `canServeHydrangeaTrace`). Deliberately not a `headAdvanced` event: trace heads move
    /// up to once a second per session, and the app's head observers (the lock fence recheck, the
    /// credential sync debounce) are about the main root's streams.
    func broadcastTraceHead(_ head: HydrangeaHead) {
        guard activeDurabilityProducerGenerationID != nil,
            let server = currentCommittedServer()
        else { return }
        server.bridge.yieldNodeBroadcast(.hydrangeaHeadAdvanced(head))
    }

    /// The trace's view of a session: this host's capturable session, with its fence generation.
    static func traceSessionContext(
        _ sessionID: SessionID, durability: any HydrangeaDurabilityDataSource
    ) async -> HydrangeaNodeTrace.SessionContext? {
        guard let session = await durability.capturableSessions().first(where: {
            $0.sessionID == sessionID.rawValue
        }) else { return nil }
        return HydrangeaNodeTrace.SessionContext(
            sessionID: sessionID, projectUUID: session.project.uuid,
            generation: session.ownerGeneration, worktree: session.worktreePath)
    }
}
