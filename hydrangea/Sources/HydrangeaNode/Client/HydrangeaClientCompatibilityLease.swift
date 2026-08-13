import Foundation
import HydrangeaProtocol
import HydrangeaMesh

/// Narrow, read/send-only bridge for app-owned consumers that move in later checkpoints. Every
/// operation revalidates the generation in `HydrangeaNode`; no raw client or lifecycle setter is
/// reachable through this lease.
actor HydrangeaNodeClientCompatibilityLease {
    nonisolated let generationID: UInt64
    private weak var node: HydrangeaNode?

    init(generationID: UInt64, node: HydrangeaNode) {
        self.generationID = generationID
        self.node = node
    }

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64? = nil
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await node?.compatibilityOpenRemoteSession(
            sessionID,
            on: deviceID,
            sinceSeq: sinceSeq,
            generationID: generationID) ?? AsyncStream { $0.finish() }
    }

    func closeRemoteSession() async {
        await node?.compatibilityCloseRemoteSession(generationID: generationID)
    }

    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async {
        await node?.compatibilitySendRemoteInput(
            input,
            to: sessionID,
            on: deviceID,
            generationID: generationID)
    }

    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async {
        await node?.compatibilityRespondRemoteApproval(
            id,
            decision,
            on: deviceID,
            generationID: generationID)
    }

    @discardableResult
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> Bool {
        await node?.compatibilitySendCommand(
            message,
            to: deviceID,
            generationID: generationID) ?? false
    }

    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await node?.compatibilityFetchTranscript(
            sessionID,
            afterSeq: afterSeq,
            from: deviceID,
            generationID: generationID) ?? AsyncStream { continuation in
                continuation.yield(.disconnected)
                continuation.finish()
            }
    }

    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        await node?.compatibilityOpenTransferChannel(
            to: deviceID,
            generationID: generationID)
    }

    func closeTransferChannel(to deviceID: String) async {
        await node?.compatibilityCloseTransferChannel(
            to: deviceID,
            generationID: generationID)
    }

    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        await node?.compatibilityFetchHydrangeaHeads(
            projectUUID: projectUUID,
            from: deviceID,
            generationID: generationID)
    }

    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await node?.compatibilityFetchHydrangeaManifests(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID,
            generationID: generationID) ?? [:]
    }

    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await node?.compatibilityFetchHydrangeaShards(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID,
            generationID: generationID) ?? [:]
    }

    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async {
        await node?.compatibilitySetHydrangeaHeadObserver(
            observer,
            generationID: generationID)
    }

    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void = {}
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await node?.compatibilityHydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued,
            generationID: generationID)
    }

    @discardableResult
    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool {
        await node?.compatibilityHydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID,
            generationID: generationID) ?? false
    }

    func refreshAfterWake(reconnectStaleTransports: Bool = true) async {
        await node?.compatibilityRefreshAfterWake(
            reconnectStaleTransports: reconnectStaleTransports,
            generationID: generationID)
    }
}

extension HydrangeaNode {
    func compatibilityOpenRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?,
        generationID: UInt64
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return AsyncStream { $0.finish() }
        }
        return await client.runtime.openRemoteSession(
            sessionID,
            on: deviceID,
            sinceSeq: sinceSeq)
    }

    func compatibilityCloseRemoteSession(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.closeRemoteSession()
    }

    func compatibilitySendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.sendRemoteInput(input, to: sessionID, on: deviceID)
    }

    func compatibilityRespondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.respondRemoteApproval(id, decision, on: deviceID)
    }

    func compatibilitySendCommand(
        _ message: ClientMsg,
        to deviceID: String,
        generationID: UInt64
    ) async -> Bool {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return false
        }
        return await client.runtime.sendCommand(message, to: deviceID)
    }

    func compatibilityFetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String,
        generationID: UInt64
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return AsyncStream { continuation in
                continuation.yield(.disconnected)
                continuation.finish()
            }
        }
        return await client.runtime.fetchTranscript(
            sessionID,
            afterSeq: afterSeq,
            from: deviceID)
    }

    func compatibilityOpenTransferChannel(
        to deviceID: String,
        generationID: UInt64
    ) async -> (any TransferChannel)? {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return nil
        }
        return await client.runtime.openCompatibilityTransferChannel(to: deviceID)
    }

    func compatibilityCloseTransferChannel(
        to deviceID: String,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.closeTransferChannel(to: deviceID)
    }

    func compatibilitySetHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.setHydrangeaHeadObserver(observer)
    }

    func compatibilityFetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String,
        generationID: UInt64
    ) async -> [HydrangeaHead]? {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return nil
        }
        return await client.runtime.fetchHydrangeaHeads(
            projectUUID: projectUUID,
            from: deviceID)
    }

    func compatibilityFetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String,
        generationID: UInt64
    ) async -> [String: Data] {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return [:]
        }
        return await client.runtime.fetchHydrangeaManifests(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID)
    }

    func compatibilityFetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String,
        generationID: UInt64
    ) async -> [String: Data] {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return [:]
        }
        return await client.runtime.fetchHydrangeaShards(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID)
    }

    func compatibilityHydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void,
        generationID: UInt64
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return nil
        }
        return await client.runtime.hydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued)
    }

    func compatibilityHydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String,
        generationID: UInt64
    ) async -> Bool {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return false
        }
        return await client.runtime.hydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID)
    }

    func compatibilityRefreshAfterWake(
        reconnectStaleTransports: Bool,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.refreshAfterWake(
            reconnectStaleTransports: reconnectStaleTransports)
    }
}
