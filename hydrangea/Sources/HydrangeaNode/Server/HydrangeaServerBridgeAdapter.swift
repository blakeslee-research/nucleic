import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaMesh
import HydrangeaTransfer

/// One bridge per server generation. Node-owned server concerns carry the generation token;
/// every other requirement is forwarded to the embedder's host bridge unchanged.
final class HydrangeaServerBridgeAdapter: SyncHostBridge, @unchecked Sendable {
    private weak var node: HydrangeaNode?
    private let generationID: UInt64
    private let hostBridge: any SyncHostBridge
    private let transferPayloadsAvailable: Bool
    /// The node's live-view delegate. When present it answers every open and forces
    /// `canServeLiveViews` on, whatever the host bridge says: the app injects itself as the host
    /// bridge, so the delegate would otherwise reach neither the Welcome nor an open, and every
    /// viewer would hide its live panels. Nil carries the host bridge's bit and opens through.
    private let liveViews: (any HydrangeaLiveViewDelegate)?
    /// Tier 3 of the transcript fetch, present only when the node borrows a mirror store. nil
    /// everywhere else, and a nil serving is exactly a no-op: the fetch answer is then whatever the
    /// host bridge returned, including its nil.
    private let mirrorServing: HydrangeaMirrorServing?
    private let storageAdvertisementProvider:
        @Sendable () async -> WireHydrangeaStoragePresence?
    private let broadcastLock = NSLock()
    private let broadcastStream: AsyncStream<HostBroadcast>
    private let broadcastContinuation: AsyncStream<HostBroadcast>.Continuation
    private var broadcastPump: Task<Void, Never>?
    private var broadcastsRetired = false
    private var recordedNodeBroadcasts = 0

    init(
        node: HydrangeaNode,
        generationID: UInt64,
        hostBridge: any SyncHostBridge,
        transferPayloadsAvailable: Bool,
        liveViews: (any HydrangeaLiveViewDelegate)? = nil,
        mirrorServing: HydrangeaMirrorServing? = nil,
        storageAdvertisementProvider: @escaping @Sendable () async ->
            WireHydrangeaStoragePresence? = { nil }
    ) {
        let channel = AsyncStream<HostBroadcast>.makeStream()
        self.node = node
        self.generationID = generationID
        self.hostBridge = hostBridge
        self.transferPayloadsAvailable = transferPayloadsAvailable
        self.liveViews = liveViews
        self.mirrorServing = mirrorServing
        self.storageAdvertisementProvider = storageAdvertisementProvider
        self.broadcastStream = channel.stream
        self.broadcastContinuation = channel.continuation
        self.broadcastPump = Task { [weak self, hostBridge] in
            let source = await hostBridge.broadcasts()
            for await broadcast in source {
                guard !Task.isCancelled else { return }
                self?.yieldBroadcast(broadcast)
            }
        }
    }

    var hostInfo: HostInfo { get async { await hostBridge.hostInfo } }
    var capabilities: WireCapabilities {
        get async {
            let base = await hostBridge.capabilities
            let storageAdvertisement = await storageAdvertisementProvider()
            // The lease channel is a live view (C5 §2.1), so serving leases forces live views on.
            let leasesServed = await node?.servesWorkspaceLeases ?? false
            let liveViewsServed: Bool? = liveViews == nil && !leasesServed ? nil : true
            let lanesServed = await node?.servesLanes ?? false
            // B9: the host's mirror switch, read each time a Welcome is built.
            var laneMirrorsServed = false
            if lanesServed {
                laneMirrorsServed = await node?.delegates.convergence?.followsSessionMirrors() ?? false
            }
            // Track S, S2 and S3: `org.hydrangea.shared.values` and `org.hydrangea.project.settings`
            // are served exactly when the node has a convergence delegate (`projectSettingsEnvironment()` is nil without one), which is
            // the app. `hydrangead` and the iOS host supply none, so they do not advertise it.
            let shareStateServed = node?.delegates.convergence != nil
            // Tenancy plan §3.5: every node of this build applies the guest roster rules, so it
            // says so; the node's flag is a test seam and is true everywhere else.
            let holdsGuests = await node?.advertisesCanHoldGuests ?? true
            guard let enabled = await node?.directPathEnabled(generationID: generationID) else {
                return base.replacingTransferEnabled(
                    transferPayloadsAvailable,
                    hydrangeaStorage: .replaced(storageAdvertisement),
                    liveViewsServed: liveViewsServed, lanesServed: lanesServed,
                    leasesServed: leasesServed, laneMirrorsServed: laneMirrorsServed,
                    shareStateServed: shareStateServed,
                    canHoldGuests: holdsGuests)
            }
            return base.replacingNodeCapabilities(
                directPathEnabled: enabled,
                transferEnabled: transferPayloadsAvailable,
                hydrangeaStorage: .replaced(storageAdvertisement),
                liveViewsServed: liveViewsServed, lanesServed: lanesServed,
                leasesServed: leasesServed, laneMirrorsServed: laneMirrorsServed,
                shareStateServed: shareStateServed,
                canHoldGuests: holdsGuests)
        }
    }
    var hostKind: PeerKind { get async { await hostBridge.hostKind } }
    var modelCatalog: WireModelCatalog { get async { await hostBridge.modelCatalog } }
    var intelligenceCatalog: WireIntelligenceCatalog {
        get async { await hostBridge.intelligenceCatalog }
    }
    var releaseChannel: ReleaseChannel? { get async { await hostBridge.releaseChannel } }

    func sessionSummaries() async -> [WireSessionSummary] {
        await hostBridge.sessionSummaries()
    }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await hostBridge.snapshot(id, sinceSeq: sinceSeq)
    }
    func snapshot(
        _ id: SessionID, sinceSeq: UInt64?, includeDescendantApprovals: Bool
    ) async -> SessionSnapshot? {
        await hostBridge.snapshot(
            id, sinceSeq: sinceSeq, includeDescendantApprovals: includeDescendantApprovals)
    }
    func descendantSessions(of id: SessionID) async -> [SessionID] {
        await hostBridge.descendantSessions(of: id)
    }
    func pendingApprovals(for id: SessionID) async -> [ApprovalRequest] {
        await hostBridge.pendingApprovals(for: id)
    }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {
        try await hostBridge.respondToApproval(id, decision, by: responder)
    }
    func resolveOwnedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws { try await hostBridge.resolveOwnedApproval(id, decision, by: responder) }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await hostBridge.sendInput(id, input)
    }
    func interrupt(_ id: SessionID, reason: String? = nil) async throws {
        try await hostBridge.interrupt(id, reason: reason)
    }
    func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        try await hostBridge.skipToolCall(id, toolCallID: toolCallID)
    }
    func revert(_ id: SessionID, toSeq: UInt64) async throws {
        try await hostBridge.revert(id, toSeq: toSeq)
    }
    func stopBackgroundWatches(_ id: SessionID) async throws {
        try await hostBridge.stopBackgroundWatches(id)
    }
    func releaseLocks(_ id: SessionID) async throws { try await hostBridge.releaseLocks(id) }
    func handleAppRequest(_ message: SyncAppMessage, from peer: SyncAppMessagePeer) async throws {
        try await hostBridge.handleAppRequest(message, from: peer)
    }
    func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage> {
        hostBridge.appEvents(for: peer)
    }
    func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        // `org.hydrangea.*` is the node's own (C5 decision 11): routed before the host is asked.
        if let node, let routed = try await node.openSDKLiveView(request, sink: sink) {
            return routed
        }
        guard let liveViews else { return try await hostBridge.openLiveView(request, sink: sink) }
        let producer = try await liveViews.openLiveView(
            HydrangeaLiveViewRequest(request), sink: HydrangeaLiveViewSink(sink))
        return HydrangeaLiveViewProducerAdapter(producer)
    }
    /// Live lanes are node-owned (B5 M1): the embedder's bridge never sees them.
    func laneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        guard let node else {
            if !request.stop {
                _ = await sink(LaneFrame(
                    subject: request.subject, epoch: 0, frameSeq: 0,
                    end: LaneEnd(reason: .notDesignated)))
            }
            return
        }
        await node.serveLaneFollow(request, from: peer, sink: sink)
    }
    func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {
        await node?.receiveLaneAck(ack, from: peer)
    }
    /// B9 W4: a follower's in-place role switch, node-owned like the other lane verbs.
    func laneRoleSwitch(_ roleSwitch: LaneRoleSwitch, from peer: SyncLanePeer) async {
        await node?.receiveLaneRoleSwitch(roleSwitch, from: peer)
    }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        try await hostBridge.cancelQueuedMessage(id, messageID)
    }
    func resolveProcessStall(
        _ id: SessionID, stallID: String, kill: Bool
    ) async throws {
        try await hostBridge.resolveProcessStall(id, stallID: stallID, kill: kill)
    }
    func dashboardSnapshot() async -> DashboardSnapshot {
        await hostBridge.dashboardSnapshot()
    }
    func startChat(_ request: StartChatRequest) async throws {
        try await hostBridge.startChat(request)
    }
    func startChatDirect(
        _ request: StartChatRequest, requestID: String, from requestingDeviceID: String
    ) async -> WireChatStarted {
        await hostBridge.startChatDirect(
            request, requestID: requestID, from: requestingDeviceID)
    }
    func captureTodo(_ request: CaptureTodoRequest) async throws {
        try await hostBridge.captureTodo(request)
    }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        try await hostBridge.dispatchTodo(id, in: projectID)
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        try await hostBridge.remoteSetTodoStatus(id, status)
    }
    func remoteDeleteTodo(_ id: TodoID) async throws {
        try await hostBridge.remoteDeleteTodo(id)
    }
    func renameSession(_ id: SessionID, to title: String) async throws {
        try await hostBridge.renameSession(id, to: title)
    }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {
        try await hostBridge.setFavorite(id, favorite)
    }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {
        try await hostBridge.setArchived(id, archived)
    }
    func markSessionDoneRemote(_ id: SessionID) async throws {
        try await hostBridge.markSessionDoneRemote(id)
    }
    func deleteSessionRemote(_ id: SessionID) async throws {
        try await hostBridge.deleteSessionRemote(id)
    }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {
        try await hostBridge.integrate(id, mode)
    }
    func discard(_ id: SessionID) async throws {
        try await hostBridge.discard(id)
    }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {
        try await hostBridge.setSessionModel(id, model)
    }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        try await hostBridge.setSessionEffort(id, effort)
    }
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws {
        try await hostBridge.setSessionIntelligence(id, level: level)
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {
        try await hostBridge.setSessionAuto(id, auto)
    }
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {
        try await hostBridge.setSessionAutoShip(id, autoShip)
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        try await hostBridge.setSessionShipBranch(id, branch)
    }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? {
        await hostBridge.sessionDiff(id)
    }
    /// Tiers 1 and 2 (live controller, owned on-disk transcript) belong to whoever holds the app
    /// state, so the host bridge is always asked first and its answer always wins. Only its nil —
    /// "this device holds nothing of its own for `id`" — falls through to tier 3, the mirrored
    /// copy. Asking in that order is what keeps an owned session's serve byte-identical to today's,
    /// and what makes a nil `mirrorServing` a provable no-op.
    func transcriptEvents(
        _ id: SessionID, afterSeq: UInt64
    ) async -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        if let owned = await hostBridge.transcriptEvents(id, afterSeq: afterSeq) {
            return owned
        }
        guard let batch = await mirrorServing?.transcriptBatch(id, afterSeq: afterSeq)
        else { return nil }
        return (batch.header, batch.revertEpoch, batch.events)
    }
    /// The bounded form of `transcriptEvents`, in the same tier order: the host bridge's own
    /// source first, then the mirrored copy (still an array) wrapped as a source.
    func transcriptSource(_ id: SessionID, afterSeq: UInt64) async -> TranscriptServe? {
        if let owned = await hostBridge.transcriptSource(id, afterSeq: afterSeq) {
            return owned
        }
        guard let batch = await mirrorServing?.transcriptBatch(id, afterSeq: afterSeq)
        else { return nil }
        return TranscriptServe(
            header: batch.header, revertEpoch: batch.revertEpoch,
            events: TranscriptArrayEventSource(batch.events))
    }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        await node?.durabilityHeads(projectUUID: projectUUID) ?? []
    }
    /// Forwarded to the embedder, unlike the head/blob trio above (§7.1). Heads and ciphertext are
    /// the node's — it owns the shard store — but an applied-pin proof is a statement about a
    /// *checkout* and the metadata database that records it, and the node has neither. Answering
    /// from the node here would be answering from mirrored shards, which is precisely what may
    /// never count as proof.
    func hydrangeaAppliedProjectPins(
        projectUUID: UUID?
    ) async -> [HydrangeaAppliedProjectPin] {
        await hostBridge.hydrangeaAppliedProjectPins(projectUUID: projectUUID)
    }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await node?.durabilityManifestBlob(id: id, projectUUID: projectUUID)
    }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? {
        await node?.durabilityShardBlob(id: id, projectUUID: projectUUID)
    }
    // The lock trio is answered from the node's own lock authority, like the manifest/shard
    // requirements above.
    //
    // The `??` defaults cover only a deallocated node, and each is the fail-closed answer:
    // "blocked", "cancelled", and — for the void release — simply not releasing.
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        await node?.lockWouldBlock(request, from: deviceID) ?? true
    }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        await node?.lockAcquire(request, from: deviceID) ?? .cancelled
    }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        await node?.lockRelease(request, from: deviceID) ?? false
    }

    func broadcasts() async -> AsyncStream<HostBroadcast> {
        broadcastStream
    }

    func yieldNodeBroadcast(_ broadcast: HostBroadcast) {
        let active = broadcastLock.nodeWithLock { () -> Bool in
            guard !broadcastsRetired else { return false }
            recordedNodeBroadcasts += 1
            return true
        }
        if active { broadcastContinuation.yield(broadcast) }
    }

    func publishStorageAdvertisement(_ presence: WireHydrangeaStoragePresence) async {
        yieldNodeBroadcast(.hydrangeaStorageChanged(presence))
    }

    func recordedNodeBroadcastCount() -> Int {
        broadcastLock.nodeWithLock { recordedNodeBroadcasts }
    }

    func retireBroadcasts() async {
        let pump: Task<Void, Never>? = broadcastLock.nodeWithLock {
            guard !broadcastsRetired else { return nil }
            broadcastsRetired = true
            let pump = broadcastPump
            broadcastPump = nil
            return pump
        }
        pump?.cancel()
        await pump?.value
        broadcastContinuation.finish()
    }

    private func yieldBroadcast(_ broadcast: HostBroadcast) {
        let active = broadcastLock.nodeWithLock { !broadcastsRetired }
        if active { broadcastContinuation.yield(broadcast) }
        // B5's live transcript tap: a synchronous note, never awaited on the broadcast path.
        if active, case .events(let sessionID, _) = broadcast {
            node?.noteLaneTranscriptActivity(sessionID)
        }
    }
    func peerSummaries() async -> [PeerSummary] {
        await node?.peerSummaries(generationID: generationID) ?? []
    }
    var localAddresses: PeerAddresses? {
        get async { await node?.localAddresses(generationID: generationID) }
    }
    func approveMacPairing(
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome {
        await node?.requestInboundMacApproval(
            generationID: generationID,
            deviceID: deviceID,
            label: label,
            staticPublicKey: staticPublicKey) ?? .declined
    }
    /// The first-pairing decision for a Mac or a `headless` device: member, guest (with a grant
    /// signed here, by a member Mac only) or declined. Asks the node's inbound pairing path, so
    /// the same one-at-a-time ceremony, 120-second deadline and host-app prompt apply.
    func decideInboundPairing(_ ask: InboundPairingAsk) async -> InboundPairingDecision {
        await node?.requestInboundPairing(
            generationID: generationID,
            deviceID: ask.deviceID,
            label: ask.label,
            staticPublicKey: ask.staticPublicKey,
            kind: ask.kind,
            requestedGrants: ask.requestedGrants) ?? .declined
    }
    func meshPeersChanged() async {
        guard await node?.serverGenerationIsCurrent(generationID) == true else { return }
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            await node?.nodeMeshPeersChanged(generationID: generationID)
            return
        }
        await node?.refreshPairedDevices(expectedGenerationID: generationID)
        guard await node?.serverGenerationIsCurrent(generationID) == true else { return }
        await hostBridge.meshPeersChanged()
    }
    func meshRoster() async -> MeshRosterPush {
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            return await node?.nodeMeshRoster(generationID: generationID) ?? MeshRosterPush()
        }
        return await hostBridge.meshRoster()
    }
    func mergeMeshRoster(_ push: MeshRosterPush, from deviceID: String) async {
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            await node?.mergeClientMeshRoster(
                push,
                from: deviceID,
                generationID: generationID)
            return
        }
        await hostBridge.mergeMeshRoster(push, from: deviceID)
    }
    func mintPairingCode() async -> String? {
        try? await node?.openServerPairingWindow(
            expectedGenerationID: generationID).qrString
    }
    func cancelPairingCode() async {
        guard let window = await node?.currentPairingWindow(generationID: generationID) else {
            return
        }
        await node?.closePairingWindow(id: window.id)
    }
    func respondToMacPairing(deviceID: String, requestID: UUID?, approve: Bool) async {
        await node?.respondToInboundPairing(
            generationID: generationID,
            deviceID: deviceID,
            requestID: requestID,
            approved: approve)
    }

    func receiveTransferOffer(
        _ offer: TransferOffer, from deviceID: String
    ) async -> [HostMsg] {
        await node?.receiveTransferOffer(offer, from: deviceID) ?? []
    }
    func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        await node?.receiveTransferChunk(chunk) ?? []
    }
    func receiveTransferCommit(_ transferID: String) async -> [HostMsg] {
        await node?.receiveTransferCommit(transferID) ?? []
    }
    func receiveTransferCancel(_ transferID: String) async {
        await node?.receiveTransferCancel(transferID)
    }
    func transferSession(_ id: SessionID, to destinationDeviceID: String) async throws {
        _ = try await node?.transferSession(TransferRequest(
            sessionID: id, destinationDeviceID: destinationDeviceID))
    }
    func receiveIntelligenceResult(
        _ result: WireIntelligenceResult, from deviceID: String
    ) async {
        await hostBridge.receiveIntelligenceResult(result, from: deviceID)
    }
    func intelligenceWorkerConnected(
        deviceID: String,
        connectionID: String,
        profile: IntelligenceWorkerProfile,
        send: @escaping @Sendable (WireIntelligenceRequest) async -> Void
    ) async {
        await hostBridge.intelligenceWorkerConnected(
            deviceID: deviceID,
            connectionID: connectionID,
            profile: profile,
            send: send)
    }
    func intelligenceWorkerDisconnected(deviceID: String, connectionID: String) async {
        await hostBridge.intelligenceWorkerDisconnected(
            deviceID: deviceID, connectionID: connectionID)
    }
    func receiveCredentialManifest(
        _ manifest: CredentialManifest, from deviceID: String
    ) async {
        await hostBridge.receiveCredentialManifest(manifest, from: deviceID)
    }
    func receiveCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await hostBridge.receiveCredentialProvision(envelope, from: deviceID)
            return
        }
        await node?.hostLandCredentialProvision(
            envelope,
            from: deviceID,
            generationID: generationID)
    }
    func credentialNeed() async -> WireCredentialNeed? {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await hostBridge.credentialNeed()
        }
        return await node?.hostCredentialNeed(generationID: generationID)
    }
    func receiveCredentialRevocation(
        _ tombstones: [CredentialTombstone], from deviceID: String
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await hostBridge.receiveCredentialRevocation(tombstones, from: deviceID)
            return
        }
        await node?.landCredentialRevocation(
            tombstones,
            excluding: deviceID,
            generationID: generationID)
    }
    func credentialTombstones() async -> [CredentialTombstone]? {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await hostBridge.credentialTombstones()
        }
        return await node?.hostCredentialTombstones(generationID: generationID)
    }
    func runnerPoolCredential() async -> WireRunnerPoolCredential? {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await hostBridge.runnerPoolCredential()
        }
        return await node?.hostRunnerPoolCredential(generationID: generationID)
    }
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        try await hostBridge.createProject(request)
    }
    /// The one fork in project creation: `materialize` reproduces pinned Hydrangea content and is
    /// node-owned, everything else is a URL clone and stays exactly where it was, on host control.
    /// The split is on the payload, not on the caller, so a peer cannot reach the node route by
    /// asking differently — and the node is handed the connection's authenticated identity rather
    /// than anything the request asserts about itself.
    func createProject(
        _ request: WireCreateProjectRequest, from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        guard request.materialize != nil else {
            return try await hostBridge.createProject(request, from: sourceDeviceID)
        }
        guard let node else {
            throw WireError(code: .unsupported, message: "This host can't materialize projects.")
        }
        return try await node.materializeProject(request, from: sourceDeviceID)
    }
    func castTips() async -> [CastTip] { await hostBridge.castTips() }
    func castCatchUp(
        origin: String, channel: String, afterSeq: UInt64
    ) async -> [CastCatchUp] {
        await hostBridge.castCatchUp(
            origin: origin, channel: channel, afterSeq: afterSeq)
    }
    func receiveComposerTyping(_ typing: WireComposerTyping, from deviceID: String) async {
        await hostBridge.receiveComposerTyping(typing, from: deviceID)
    }
    func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String, from sourceDeviceID: String
    ) async -> WireChatStarted {
        await node?.dispatch(chat: request, requestID: requestID, from: sourceDeviceID)
            ?? WireChatStarted(
                requestID: requestID,
                error: "This host can't accept mesh dispatches.")
    }
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await hostBridge.beginAgentLogin(request, from: deviceID, send: send)
            return
        }
        guard let stream = await node?.hostBeginAgentLogin(
            request,
            from: deviceID,
            generationID: generationID)
        else { return }
        for await event in stream {
            guard await node?.serverGenerationIsCurrent(generationID) == true else { return }
            switch event {
            case .challenge(let challenge): await send(.agentLoginChallenge(challenge))
            case .result(let result): await send(.agentLoginResult(result))
            }
        }
    }
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await hostBridge.deliverAgentLoginCallback(callback)
            return
        }
        await node?.hostDeliverAgentLoginCallback(
            callback,
            generationID: generationID)
    }
    func cancelAgentLogin(requestID: String) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await hostBridge.cancelAgentLogin(requestID: requestID)
            return
        }
        await node?.hostCancelAgentLogin(
            requestID: requestID,
            generationID: generationID)
    }
    func providerAuthStatuses() async -> [WireProviderAuthStatus] {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await hostBridge.providerAuthStatuses()
        }
        return await node?.hostProviderAuthStatuses(generationID: generationID) ?? []
    }
    var syncedSettings: SyncedSettings { get async { await hostBridge.syncedSettings } }
    func updateSyncedSettings(_ settings: SyncedSettings) async {
        await hostBridge.updateSyncedSettings(settings)
    }
}

private extension NSLock {
    func nodeWithLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

extension HydrangeaNode {
    func clientGenerationIsNodeOwned(_ generationID: UInt64) -> Bool {
        currentCommittedServer(expectedGenerationID: generationID) != nil
    }

    func serverGenerationIsCurrent(_ generationID: UInt64) -> Bool {
        currentCommittedServer(expectedGenerationID: generationID) != nil
    }

    func directPathEnabled(generationID: UInt64) -> Bool? {
        guard let committedServer = currentCommittedServer(
            expectedGenerationID: generationID)
        else { return nil }
        return committedServer.configuration.transports.directPathEnabled
    }

    func currentPairingWindow(generationID: UInt64) -> HydrangeaPairingWindow? {
        guard serverGenerationIsCurrent(generationID),
              pairingWindowGenerationID == generationID
        else { return nil }
        return pairingWindowSnapshot
    }
}

/// Whether a capability overlay touches the storage posture at all. A plain
/// `WireHydrangeaStoragePresence?` parameter cannot say that: `nil` means "advertise no storage",
/// so defaulting it to `nil` made every overlay that only meant to flip a transport flag silently
/// retract a live advertisement.
enum WireHydrangeaStorageOverlay {
    /// Keep whatever the receiver already advertises.
    case unchanged
    /// Advertise exactly this — including `nil`, which deliberately retracts the advertisement.
    case replaced(WireHydrangeaStoragePresence?)

    func applied(to current: WireHydrangeaStoragePresence?) -> WireHydrangeaStoragePresence? {
        switch self {
        case .unchanged: current
        case .replaced(let presence): presence
        }
    }
}

// Internal rather than `private` so a test can reach `replacingNodeCapabilities` directly. This
// overlay is a positional re-list of every capability, so a field forgotten here compiles cleanly
// and silently advertises `false` for it on the whole node path — and that path is the one whose
// advertisement decides whether the crypto floor may rise (SDK design §7.1.1). Exercising it
// through the adapter would need a full node harness to pin one line of re-listing.
extension WireCapabilities {
    func replacingTransferEnabled(
        _ enabled: Bool,
        hydrangeaStorage: WireHydrangeaStorageOverlay = .unchanged,
        liveViewsServed: Bool? = nil,
        lanesServed: Bool = false,
        leasesServed: Bool = false,
        laneMirrorsServed: Bool = false,
        shareStateServed: Bool = false,
        canHoldGuests: Bool = true
    ) -> WireCapabilities {
        replacingNodeCapabilities(
            directPathEnabled: canDirectConnect,
            transferEnabled: enabled,
            hydrangeaStorage: hydrangeaStorage,
            liveViewsServed: liveViewsServed,
            lanesServed: lanesServed,
            leasesServed: leasesServed,
            laneMirrorsServed: laneMirrorsServed,
            shareStateServed: shareStateServed,
            canHoldGuests: canHoldGuests)
    }

    func replacingNodeCapabilities(
        directPathEnabled: Bool,
        transferEnabled: Bool,
        hydrangeaStorage: WireHydrangeaStorageOverlay = .unchanged,
        liveViewsServed: Bool? = nil,
        lanesServed: Bool = false,
        leasesServed: Bool = false,
        laneMirrorsServed: Bool = false,
        shareStateServed: Bool = false,
        canHoldGuests: Bool = true
    ) -> WireCapabilities {
        let hydrangeaStorage = hydrangeaStorage.applied(to: self.hydrangeaStorage)
        return WireCapabilities(
            canModifyToolInput: canModifyToolInput,
            allowAlwaysScopes: allowAlwaysScopes,
            canFetchDiff: canFetchDiff,
            canListPeers: canListPeers,
            canUpdateAddresses: canUpdateAddresses,
            canReceiveSessionTransfer: transferEnabled && canReceiveSessionTransfer,
            canSyncRoster: canSyncRoster,
            canSyncTranscripts: canSyncTranscripts,
            canPushLiveActivity: canPushLiveActivity,
            canPushToStartLiveActivity: canPushToStartLiveActivity,
            canMintPairingCode: canMintPairingCode,
            canReceiveForegroundState: canReceiveForegroundState,
            canDelegateIntelligence: canDelegateIntelligence,
            canReceiveSealedCredentials: canReceiveSealedCredentials,
            canCreateProjects: canCreateProjects,
            canCast: canCast,
            canStreamComposer: canStreamComposer,
            canAcknowledgeDispatch: canAcknowledgeDispatch,
            canSyncSettings: canSyncSettings,
            canDirectConnect: directPathEnabled,
            canBrokerAgentLogin: canBrokerAgentLogin,
            canRevokeCredentials: canRevokeCredentials,
            canResolveProcessStall: canResolveProcessStall,
            canTransferOnRequest: transferEnabled && canTransferOnRequest,
            canServeHydrangea: canServeHydrangea,
            hydrangeaStorage: hydrangeaStorage,
            canMarkSessionDone: canMarkSessionDone,
            canRouteIntelligence: canRouteIntelligence,
            canStartChatDirect: canStartChatDirect,
            canStartChatOnRequestingDevice: canStartChatOnRequestingDevice,
            // Forced, not carried through, and this is the one field in the overlay that is.
            //
            // `canOpenSealedV2` is a fact about the *binary serving this Welcome*, not a policy the
            // embedder chooses: this module links `HydrangeaCore`, whose `open(_:)` resolves every
            // `BlobVersion`, so any Welcome that leaves the node path is honestly v2-open-capable.
            // The embedder's `SyncHostBridge` cannot know that about us and has no business
            // asserting it — and if we asked it to, the failure mode is silent and expensive: an
            // adopter who simply forgets the literal advertises `false` from a host that can in
            // fact open the blob, which flaps the peer into the fleet gate's `regressed` list and
            // holds the crypto floor down over a bookkeeping slip (SDK design §7.1.1, §7.4 step 5).
            // Forcing it here is safe in the direction that matters: it can only ever be true.
            //
            // `maxDecodableWireDialect` stays a pass-through — that one really is the embedder's,
            // since the decode ceiling comes from its `SyncProtocol` build, not from ours.
            // This overlay is a positional re-list of every capability, so omitting a field here
            // compiles cleanly and silently advertises `false` for it on the entire node path.
            // Both behaviours are pinned by `nodeCapabilityOverlayForcesSealedV2Advertisement`.
            canOpenSealedV2: true,
            maxDecodableWireDialect: maxDecodableWireDialect,
            // Forced for the same reason, and the only other field in this overlay that is.
            // `canRestoreHydrangeaRetainedRootsV1` is likewise a fact about the binary serving
            // this Welcome: this module links the retained-root machinery, so a head's
            // `retention` roots are honored on every node path. Asking the embedder to assert it
            // has a worse failure mode than the sealed-v2 one — a forgotten literal here
            // advertises "retains nothing" from a host that does retain, and the peer that
            // believes it collects manifests an older-generation restore needs, with no undo.
            canRestoreHydrangeaRetainedRootsV1: true,
            canSkipToolCall: canSkipToolCall,
            canRevertSession: canRevertSession,
            canStopBackgroundWatches: canStopBackgroundWatches,
            canReleaseLocks: canReleaseLocks,
            canServeTreeApprovals: canServeTreeApprovals,
            canRouteAppMessages: canRouteAppMessages,
            canServeUnifiedProjection: canServeUnifiedProjection,
            // Carried through, not forced. Unlike `canOpenSealedV2`, this is not a fact about the
            // binary: linking the node does not mean the embedder can reproduce a pinned checkout,
            // and this same bit is also the host's writer-head *receive* promise, which peers use
            // to decide whether a writer-bearing lock release may be proxied here. The embedder
            // asserts its static *build* capability (§4.3): a Welcome is sent once per connection,
            // so live readiness rides the presence card instead, where it can change.
            canMaterializeProjects: canMaterializeProjects,
            // Carried through unless overridden: whether a live-view producer exists is the
            // embedder's to say, and `HydrangeaHostDelegateBridge` says it from whether a
            // live-view delegate was supplied.
            canServeLiveViews: liveViewsServed ?? canServeLiveViews,
            // Forced from the node, like `canOpenSealedV2`: the lane server is node code, so
            // whether this host serves and holds lanes (B5 §4.2) is the node's fact, not the
            // embedder's. False keeps the key off the Welcome entirely.
            canFollowLanes: lanesServed,
            // Forced from the node, like `canFollowLanes`: the lease service is node code behind
            // `Delegates.workspaceLeases` and `Configuration.leaseServing` (C5 §2.2 row 1). False
            // keeps the key off the Welcome entirely.
            canServeWorkspaceLeases: leasesServed,
            // Forced from the node, like `canFollowLanes`: the mirror role is served by the node's
            // lane server, behind the convergence delegate's `followsSessionMirrors` (B9 §3.9).
            // Never without lanes; false keeps the key off the Welcome entirely.
            canServeLaneMirrors: lanesServed && laneMirrorsServed,
            // Forced from the node, like `canServeWorkspaceLeases`: the view is node code behind
            // the convergence delegate (see `capabilities`). False keeps the key off the Welcome.
            canShareState: shareStateServed,
            // Forced from the node, like `canServeLaneMirrors`: the in-place role switch (B9 W4)
            // is the node's lane server, and only a host serving mirrors has one to switch.
            canSwitchLaneRoles: lanesServed && laneMirrorsServed,
            // Forced from the node, like `canOpenSealedV2`: the guest roster rules (filtered
            // pushes, guest pins at the grant's floor) are node and mesh code, not something an
            // embedder's bridge can promise. Defaults true; only a test passes false, to stand in
            // for a build that predates guests.
            canHoldGuests: canHoldGuests)
    }
}

/// Raised when a remote peer asks for a control requirement on a host configured with the
/// observation scope only (§5.11 phone profile). Control fails closed rather than silently
/// succeeding: nothing acts on the app's behalf that the adopter did not supply a witness for.
///
/// `CustomStringConvertible` is load-bearing, not decoration: the connection handler's generic
/// error path reports a thrown error as `WireError(message: "\(error)")`, and interpolating an
/// error that only conforms to `LocalizedError` reflects the type instead of reading
/// `errorDescription` — which would put this private type's *name* on the wire and leave the
/// message below unreachable. The type stays private and is never encoded as a DTO.
private struct HydrangeaHostControlUnavailable: LocalizedError, CustomStringConvertible {
    var description: String { "This host does not offer remote control." }
    var errorDescription: String? { description }
}

/// The public delegate can run a node without a migration bridge. During checkpoint 2a the app
/// injects its existing `SyncHostBridge` instead; this adapter remains the daemon-ready fallback.
///
/// The two host scopes are held separately so an observation-only host still answers every read.
final class HydrangeaHostDelegateBridge: SyncHostBridge, @unchecked Sendable {
    private let observation: any HydrangeaHostObservationDelegate
    private let controlDelegate: (any HydrangeaHostControlDelegate)?
    private let appMessageDelegate: (any HydrangeaAppMessageDelegate)?
    private let liveViewDelegate: (any HydrangeaLiveViewDelegate)?

    init(
        observation: any HydrangeaHostObservationDelegate,
        control: (any HydrangeaHostControlDelegate)?,
        appMessages: (any HydrangeaAppMessageDelegate)? = nil,
        liveViews: (any HydrangeaLiveViewDelegate)? = nil
    ) {
        self.observation = observation
        self.controlDelegate = control
        self.appMessageDelegate = appMessages
        self.liveViewDelegate = liveViews
    }

    /// A full-scope witness populates both halves — identical behavior to the pre-split bridge —
    /// and its app-message half too when it happens to carry one. Hard-coding `nil` here made an
    /// adopter that conformed to both protocols silently lose app routing on this path only.
    convenience init(delegate: any HydrangeaHostDelegate) {
        self.init(
            observation: delegate, control: delegate,
            appMessages: delegate as? any HydrangeaAppMessageDelegate,
            liveViews: delegate as? any HydrangeaLiveViewDelegate)
    }

    private func control() throws -> any HydrangeaHostControlDelegate {
        guard let controlDelegate else { throw HydrangeaHostControlUnavailable() }
        return controlDelegate
    }

    var hostInfo: HostInfo { get async { await observation.hostSnapshot().hostInfo } }
    /// The live-view bit is the one capability this bridge decides rather than the snapshot:
    /// it is true exactly when a delegate exists to answer an open, so an embedder cannot
    /// advertise views it has no producer for, nor supply a producer nobody learns about.
    var capabilities: WireCapabilities {
        get async {
            let base = await observation.hostSnapshot().capabilities
            return base.replacingNodeCapabilities(
                directPathEnabled: base.canDirectConnect,
                // Transfer bits are ANDed with this flag, so `true` carries them through.
                transferEnabled: true,
                liveViewsServed: liveViewDelegate != nil)
        }
    }
    var hostKind: PeerKind { get async { await observation.hostSnapshot().hostKind } }
    var modelCatalog: WireModelCatalog {
        get async { await observation.hostSnapshot().modelCatalog }
    }
    var intelligenceCatalog: WireIntelligenceCatalog {
        get async { await observation.hostSnapshot().intelligenceCatalog }
    }
    var releaseChannel: ReleaseChannel? {
        get async { await observation.hostSnapshot().releaseChannel }
    }
    func sessionSummaries() async -> [WireSessionSummary] { await observation.sessionSummaries() }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await observation.sessionSnapshot(id, sinceSeq: sinceSeq)
    }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws { try await control().respondToApproval(id, decision, by: responder) }
    func resolveOwnedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws { try await control().resolveOwnedApproval(id, decision, by: responder) }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await control().sendInput(id, input)
    }
    func interrupt(_ id: SessionID, reason: String? = nil) async throws {
        try await control().interrupt(id, reason: reason)
    }
    func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        try await control().skipToolCall(id, toolCallID: toolCallID)
    }
    func revert(_ id: SessionID, toSeq: UInt64) async throws {
        try await control().revert(id, toSeq: toSeq)
    }
    func stopBackgroundWatches(_ id: SessionID) async throws {
        try await control().stopBackgroundWatches(id)
    }
    func releaseLocks(_ id: SessionID) async throws { try await control().releaseLocks(id) }
    func handleAppRequest(_ message: SyncAppMessage, from peer: SyncAppMessagePeer) async throws {
        guard let appMessageDelegate else { throw HydrangeaHostControlUnavailable() }
        try await appMessageDelegate.handleAppRequest(
            HydrangeaAppMessage(namespace: message.namespace, body: message.body),
            from: HydrangeaAppMessagePeer(
                deviceID: peer.deviceID, deviceName: peer.deviceName,
                grantedScope: peer.grantedScope))
    }
    func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage> {
        guard let appMessageDelegate else { return AsyncStream { $0.finish() } }
        let source = appMessageDelegate.appEvents(for: HydrangeaAppMessagePeer(
            deviceID: peer.deviceID, deviceName: peer.deviceName,
            grantedScope: peer.grantedScope))
        return AsyncStream { continuation in
            let task = Task {
                for await message in source {
                    continuation.yield(SyncAppMessage(
                        namespace: message.namespace, body: message.body))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard let liveViewDelegate else { throw LiveViewTerminated(reason: .unsupported) }
        let producer = try await liveViewDelegate.openLiveView(
            HydrangeaLiveViewRequest(request), sink: HydrangeaLiveViewSink(sink))
        return HydrangeaLiveViewProducerAdapter(producer)
    }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        try await control().cancelQueuedMessage(id, messageID)
    }
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws {
        try await control().resolveProcessStall(id, stallID: stallID, kill: kill)
    }
    func dashboardSnapshot() async -> DashboardSnapshot { await observation.dashboardSnapshot() }
    func startChat(_ request: StartChatRequest) async throws {
        try await control().startChat(request)
    }
    func captureTodo(_ request: CaptureTodoRequest) async throws {
        try await control().captureTodo(request)
    }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        try await control().dispatchTodo(id, in: projectID)
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        try await control().remoteSetTodoStatus(id, status)
    }
    func remoteDeleteTodo(_ id: TodoID) async throws { try await control().remoteDeleteTodo(id) }
    func renameSession(_ id: SessionID, to title: String) async throws {
        try await control().renameSession(id, to: title)
    }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {
        try await control().setFavorite(id, favorite)
    }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {
        try await control().setArchived(id, archived)
    }
    func markSessionDoneRemote(_ id: SessionID) async throws {
        try await control().markSessionDoneRemote(id)
    }
    func deleteSessionRemote(_ id: SessionID) async throws {
        try await control().deleteSessionRemote(id)
    }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {
        try await control().integrate(id, mode)
    }
    func discard(_ id: SessionID) async throws { try await control().discard(id) }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {
        try await control().setSessionModel(id, model)
    }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        try await control().setSessionEffort(id, effort)
    }
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws {
        try await control().setSessionIntelligence(id, level: level)
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {
        try await control().setSessionAuto(id, auto)
    }
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {
        try await control().setSessionAutoShip(id, autoShip)
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        try await control().setSessionShipBranch(id, branch)
    }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? {
        await observation.sessionDiff(id)
    }
    func transcriptEvents(
        _ id: SessionID, afterSeq: UInt64
    ) async -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        guard let batch = await observation.transcriptBatch(id, afterSeq: afterSeq)
        else { return nil }
        return (batch.header, batch.revertEpoch, batch.events)
    }
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func broadcasts() async -> AsyncStream<HostBroadcast> {
        let source = await observation.hostEvents()
        return AsyncStream { continuation in
            let task = Task {
                for await event in source { continuation.yield(event.hostBroadcast) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        try await control().createProject(request)
    }
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) async {
        guard let control = controlDelegate else { return }
        let events = await control.beginAgentLogin(request, from: deviceID)
        Task {
            for await event in events {
                switch event {
                case .challenge(let challenge): await send(.agentLoginChallenge(challenge))
                case .result(let result): await send(.agentLoginResult(result))
                }
            }
        }
    }
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {
        await controlDelegate?.deliverAgentLoginCallback(callback)
    }
    func cancelAgentLogin(requestID: String) async {
        await controlDelegate?.cancelAgentLogin(requestID: requestID)
    }
    func providerAuthStatuses() async -> [WireProviderAuthStatus] {
        await controlDelegate?.providerAuthStatuses() ?? []
    }
}

private extension HydrangeaHostEvent {
    var hostBroadcast: HostBroadcast {
        switch self {
        case .events(let sessionID, let events): .events(sessionID, events)
        case .approvalRequested(let request): .approvalRequested(request)
        case .approvalResolved(let resolution): .approvalResolved(resolution)
        case .sessionUpdated(let summary): .sessionUpdated(summary)
        case .sessionListChanged(let summaries): .sessionList(summaries)
        case .dashboardChanged(let snapshot): .dashboard(snapshot)
        case .toolSummariesChanged(let sessionID, let summaries):
            .toolSummaries(sessionID, summaries)
        case .transcriptReverted(let sessionID, let throughSeq, let revertEpoch):
            .transcriptReverted(
                sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch)
        case .intelligenceCatalogChanged(let catalog): .intelligenceCatalog(catalog)
        }
    }
}
