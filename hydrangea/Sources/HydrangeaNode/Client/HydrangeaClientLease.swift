import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer

/// Narrow, read/send-only handle onto the committed node client, held by the app for the calls
/// it still originates. Every operation revalidates the generation in `HydrangeaNode`; no raw
/// client or lifecycle setter is reachable through this lease.
public actor HydrangeaNodeClientLease {
    public nonisolated let generationID: UInt64
    private weak var node: HydrangeaNode?

    init(generationID: UInt64, node: HydrangeaNode) {
        self.generationID = generationID
        self.node = node
    }

    public func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64? = nil
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await node?.openRemoteSession(
            sessionID,
            on: deviceID,
            sinceSeq: sinceSeq,
            generationID: generationID) ?? AsyncStream { $0.finish() }
    }

    public func closeRemoteSession() async {
        await node?.closeRemoteSession(generationID: generationID)
    }

    public func openLiveView(
        namespace: String,
        sessionID: SessionID?,
        params: JSONValue = .null,
        resume: LiveViewResume? = nil,
        paused: Bool = false,
        on deviceID: String
    ) async throws -> LiveView {
        guard let node else {
            throw WireError(code: .unsupported, message: "node client unavailable")
        }
        return try await node.openLiveView(
            namespace: namespace,
            sessionID: sessionID,
            params: params,
            resume: resume,
            paused: paused,
            on: deviceID,
            generationID: generationID)
    }

    /// Send user input to a session on a peer Mac. `.noSession` also covers a released lease or a
    /// retired node generation; see `PeerClient.sendRemoteInput` for the other results.
    @discardableResult
    public func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        await node?.sendRemoteInput(
            input,
            to: sessionID,
            on: deviceID,
            generationID: generationID) ?? .noSession
    }

    /// Answer an approval on a peer Mac. `.noSession` also covers a released lease or a retired
    /// node generation; see `PeerClient.respondRemoteApproval` for the other results.
    @discardableResult
    public func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        await node?.respondRemoteApproval(
            id,
            decision,
            on: deviceID,
            generationID: generationID) ?? .noSession
    }

    /// Send a control verb to a peer Mac. `.noSession` also covers a released lease or a retired
    /// node generation; see `PeerClient.sendCommand` for the other results.
    @discardableResult
    public func sendCommand(
        _ message: ClientMsg, to deviceID: String
    ) async -> SyncClient.SendResult {
        await node?.sendCommand(
            message,
            to: deviceID,
            generationID: generationID) ?? .noSession
    }

    /// Start a chat on the peer that owns the project, and wait for the created session's id.
    /// The correlated sibling of `sendCommand(.startChat…)` — see `HydrangeaNode.startDirectChat`.
    public func startDirectChat(
        _ request: StartChatRequest,
        on deviceID: String,
        options: HydrangeaRequestOptions
    ) async throws -> WireChatStarted {
        guard let node else { throw HydrangeaRemoteRequestError.meshOffline }
        return try await node.startDirectChat(
            request,
            on: deviceID,
            options: options,
            generationID: generationID)
    }

    /// Resolve or clone a project on a peer while retaining the lease's generation fence.
    public func createRemoteProject(
        _ request: WireCreateProjectRequest,
        on deviceID: String,
        options: HydrangeaRequestOptions
    ) async throws -> WireProjectCreated {
        guard let node else { throw HydrangeaRemoteRequestError.meshOffline }
        return try await node.createRemoteProject(
            request,
            on: deviceID,
            options: options,
            generationID: generationID)
    }

    public func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void = {}
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await node?.hydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued,
            generationID: generationID)
    }

    /// Why a lock acquire against `deviceID` would go unanswered right now (read-only). A released
    /// lease or a torn-down client reports `.unknownPeer`, which is also what an acquire's `nil`
    /// would mean there.
    public func hydrangeaLockAuthorityConnection(
        to deviceID: String
    ) async -> PeerClient.LockAuthorityConnection {
        await node?.hydrangeaLockAuthorityConnection(to: deviceID, generationID: generationID)
            ?? .unknownPeer
    }

    @discardableResult
    public func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool {
        await node?.hydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID,
            generationID: generationID) ?? false
    }

    public func refreshAfterWake(reconnectStaleTransports: Bool = true) async {
        await node?.refreshAfterWake(
            reconnectStaleTransports: reconnectStaleTransports,
            generationID: generationID)
    }

    public func reconcile() async {
        await node?.reconcile(generationID: generationID)
    }

    public func pushRoster(_ roster: MeshRosterPush) async {
        await node?.pushRoster(roster, generationID: generationID)
    }

    public func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        await node?.pushCredentialRevocation(
            tombstones,
            generationID: generationID)
    }
}

extension HydrangeaNode {
    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?,
        generationID: UInt64
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return AsyncStream { $0.finish() }
        }
        let stream = await client.runtime.openRemoteSession(
            sessionID,
            on: deviceID,
            sinceSeq: sinceSeq)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            await client.runtime.closeRemoteSession()
            return AsyncStream { $0.finish() }
        }
        return stream
    }

    func closeRemoteSession(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.closeRemoteSession()
    }

    /// A view opened by a generation that was replaced mid-open is closed rather than handed
    /// back, like `openRemoteSession`'s subscription.
    func openLiveView(
        namespace: String,
        sessionID: SessionID?,
        params: JSONValue,
        resume: LiveViewResume?,
        paused: Bool,
        on deviceID: String,
        generationID: UInt64
    ) async throws -> LiveView {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            throw WireError(code: .unsupported, message: "node client generation retired")
        }
        let view = try await client.runtime.openLiveView(
            namespace: namespace,
            sessionID: sessionID,
            params: params,
            resume: resume,
            paused: paused,
            on: deviceID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            await view.close()
            throw WireError(code: .unsupported, message: "node client generation retired")
        }
        return view
    }

    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String,
        generationID: UInt64
    ) async -> SyncClient.SendResult {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return .noSession
        }
        return await client.runtime.sendRemoteInput(input, to: sessionID, on: deviceID)
    }

    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String,
        generationID: UInt64
    ) async -> SyncClient.SendResult {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return .noSession
        }
        return await client.runtime.respondRemoteApproval(id, decision, on: deviceID)
    }

    func sendCommand(
        _ message: ClientMsg,
        to deviceID: String,
        generationID: UInt64
    ) async -> SyncClient.SendResult {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return .noSession
        }
        let result = await client.runtime.sendCommand(message, to: deviceID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            return .noSession
        }
        return result
    }

    func startDirectChat(
        _ request: StartChatRequest,
        on deviceID: String,
        options: HydrangeaRequestOptions,
        generationID: UInt64
    ) async throws -> WireChatStarted {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            throw HydrangeaRemoteRequestError.meshOffline
        }
        return try await startDirectChat(request, on: deviceID, options: options)
    }

    func createRemoteProject(
        _ request: WireCreateProjectRequest,
        on deviceID: String,
        options: HydrangeaRequestOptions,
        generationID: UInt64
    ) async throws -> WireProjectCreated {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            throw HydrangeaRemoteRequestError.meshOffline
        }
        return try await createRemoteProject(request, on: deviceID, options: options)
    }

    func hydrangeaLockAcquire(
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
        let result = await client.runtime.hydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return nil }
        return result
    }

    func hydrangeaLockAuthorityConnection(
        to deviceID: String,
        generationID: UInt64
    ) async -> PeerClient.LockAuthorityConnection {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return .unknownPeer
        }
        return await client.runtime.lockAuthorityConnection(to: deviceID)
    }

    func hydrangeaLockRelease(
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
        let result = await client.runtime.hydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return false }
        return result
    }

    func refreshAfterWake(
        reconnectStaleTransports: Bool,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.refreshAfterWake(
            reconnectStaleTransports: reconnectStaleTransports)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await republishLocalAddresses(generationID: generationID)
    }

    func reconcile(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.reconcile()
    }

    func pushRoster(_ roster: MeshRosterPush, generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await client.runtime.pushRoster(roster)
    }

    func pushCredentialRevocation(
        _ tombstones: [CredentialTombstone],
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        // Credential vault plan §6.1 (W4, the thirteenth path): a vault deletion originates only
        // through the replicator, never from the embedder, so every `vault-entry/` kind (a
        // malformed one included) is dropped here before the send.
        let outgoing = tombstones.filter { !$0.kind.isVaultEntry }
        if outgoing.count != tombstones.count {
            diagnosticsLog.append(
                subsystem: .client,
                message: "vault: dropped \(tombstones.count - outgoing.count) tombstone(s) from the embedder",
                at: serverDependencies.clock.now())
        }
        guard !outgoing.isEmpty else { return }
        await client.runtime.pushCredentialRevocation(outgoing)
    }
}
