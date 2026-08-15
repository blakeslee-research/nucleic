import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer

/// One bridge per server generation. Node-owned server concerns carry the generation token;
/// every other requirement is forwarded to the temporary compatibility bridge unchanged.
final class HydrangeaServerBridgeAdapter: SyncHostBridge, @unchecked Sendable {
    private weak var node: HydrangeaNode?
    private let generationID: UInt64
    private let compatibilityBridge: any SyncHostBridge
    private let transferPayloadsAvailable: Bool
    private let broadcastLock = NSLock()
    private let broadcastStream: AsyncStream<HostBroadcast>
    private let broadcastContinuation: AsyncStream<HostBroadcast>.Continuation
    private var compatibilityBroadcastPump: Task<Void, Never>?
    private var broadcastsRetired = false
    private var recordedNodeBroadcasts = 0

    init(
        node: HydrangeaNode,
        generationID: UInt64,
        compatibilityBridge: any SyncHostBridge,
        transferPayloadsAvailable: Bool
    ) {
        let channel = AsyncStream<HostBroadcast>.makeStream()
        self.node = node
        self.generationID = generationID
        self.compatibilityBridge = compatibilityBridge
        self.transferPayloadsAvailable = transferPayloadsAvailable
        self.broadcastStream = channel.stream
        self.broadcastContinuation = channel.continuation
        self.compatibilityBroadcastPump = Task { [weak self, compatibilityBridge] in
            let source = await compatibilityBridge.broadcasts()
            for await broadcast in source {
                guard !Task.isCancelled else { return }
                self?.yieldBroadcast(broadcast)
            }
        }
    }

    var hostInfo: HostInfo { get async { await compatibilityBridge.hostInfo } }
    var capabilities: WireCapabilities {
        get async {
            let base = await compatibilityBridge.capabilities
            guard let enabled = await node?.directPathEnabled(generationID: generationID) else {
                return base.replacingTransferEnabled(transferPayloadsAvailable)
            }
            return base.replacingNodeCapabilities(
                directPathEnabled: enabled,
                transferEnabled: transferPayloadsAvailable)
        }
    }
    var hostKind: PeerKind { get async { await compatibilityBridge.hostKind } }
    var modelCatalog: WireModelCatalog { get async { await compatibilityBridge.modelCatalog } }
    var intelligenceCatalog: WireIntelligenceCatalog {
        get async { await compatibilityBridge.intelligenceCatalog }
    }
    var releaseChannel: ReleaseChannel? { get async { await compatibilityBridge.releaseChannel } }

    func sessionSummaries() async -> [WireSessionSummary] {
        await compatibilityBridge.sessionSummaries()
    }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await compatibilityBridge.snapshot(id, sinceSeq: sinceSeq)
    }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {
        try await compatibilityBridge.respondToApproval(id, decision, by: responder)
    }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await compatibilityBridge.sendInput(id, input)
    }
    func interrupt(_ id: SessionID) async throws {
        try await compatibilityBridge.interrupt(id)
    }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        try await compatibilityBridge.cancelQueuedMessage(id, messageID)
    }
    func resolveProcessStall(
        _ id: SessionID, stallID: String, kill: Bool
    ) async throws {
        try await compatibilityBridge.resolveProcessStall(id, stallID: stallID, kill: kill)
    }
    func dashboardSnapshot() async -> DashboardSnapshot {
        await compatibilityBridge.dashboardSnapshot()
    }
    func startChat(_ request: StartChatRequest) async throws {
        try await compatibilityBridge.startChat(request)
    }
    func captureTodo(_ request: CaptureTodoRequest) async throws {
        try await compatibilityBridge.captureTodo(request)
    }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        try await compatibilityBridge.dispatchTodo(id, in: projectID)
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        try await compatibilityBridge.remoteSetTodoStatus(id, status)
    }
    func remoteDeleteTodo(_ id: TodoID) async throws {
        try await compatibilityBridge.remoteDeleteTodo(id)
    }
    func renameSession(_ id: SessionID, to title: String) async throws {
        try await compatibilityBridge.renameSession(id, to: title)
    }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {
        try await compatibilityBridge.setFavorite(id, favorite)
    }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {
        try await compatibilityBridge.setArchived(id, archived)
    }
    func markSessionDoneRemote(_ id: SessionID) async throws {
        try await compatibilityBridge.markSessionDoneRemote(id)
    }
    func deleteSessionRemote(_ id: SessionID) async throws {
        try await compatibilityBridge.deleteSessionRemote(id)
    }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {
        try await compatibilityBridge.integrate(id, mode)
    }
    func discard(_ id: SessionID) async throws {
        try await compatibilityBridge.discard(id)
    }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {
        try await compatibilityBridge.setSessionModel(id, model)
    }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        try await compatibilityBridge.setSessionEffort(id, effort)
    }
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws {
        try await compatibilityBridge.setSessionIntelligence(id, level: level)
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {
        try await compatibilityBridge.setSessionAuto(id, auto)
    }
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {
        try await compatibilityBridge.setSessionAutoShip(id, autoShip)
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        try await compatibilityBridge.setSessionShipBranch(id, branch)
    }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? {
        await compatibilityBridge.sessionDiff(id)
    }
    func transcriptEvents(
        _ id: SessionID, afterSeq: UInt64
    ) async -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        await compatibilityBridge.transcriptEvents(id, afterSeq: afterSeq)
    }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.durabilityHeads(projectUUID: projectUUID) ?? []
        }
        return await compatibilityBridge.hydrangeaHeads(projectUUID: projectUUID)
    }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.durabilityManifestBlob(id: id, projectUUID: projectUUID)
        }
        return await compatibilityBridge.hydrangeaManifestBlob(id: id, projectUUID: projectUUID)
    }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.durabilityShardBlob(id: id, projectUUID: projectUUID)
        }
        return await compatibilityBridge.hydrangeaShardBlob(id: id, projectUUID: projectUUID)
    }
    // The lock trio branches on the same durability-ownership selector as the manifest/shard
    // requirements above. Under `.nodeOwned` the node answers from its own authority; under
    // `.compatibilityHook` these forward BYTE-IDENTICALLY to the displaced app implementation,
    // which is what makes the selector a rollback (HYDRANGEA_SDK_DESIGN checkpoint 2c).
    //
    // The `??` defaults cover only a deallocated node, and each is the fail-closed answer:
    // "blocked", "cancelled", and — for the void release — simply not releasing.
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.lockWouldBlock(request, from: deviceID) ?? true
        }
        return await compatibilityBridge.hydrangeaLockWouldBlock(request, from: deviceID)
    }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.lockAcquire(request, from: deviceID) ?? .cancelled
        }
        return await compatibilityBridge.hydrangeaLockAcquire(request, from: deviceID)
    }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async {
        if await node?.durabilityIsNodeOwned == true {
            await node?.lockRelease(request, from: deviceID)
            return
        }
        await compatibilityBridge.hydrangeaLockRelease(request, from: deviceID)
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

    func recordedNodeBroadcastCount() -> Int {
        broadcastLock.nodeWithLock { recordedNodeBroadcasts }
    }

    func retireBroadcasts() async {
        let pump: Task<Void, Never>? = broadcastLock.nodeWithLock {
            guard !broadcastsRetired else { return nil }
            broadcastsRetired = true
            let pump = compatibilityBroadcastPump
            compatibilityBroadcastPump = nil
            return pump
        }
        pump?.cancel()
        await pump?.value
        broadcastContinuation.finish()
    }

    private func yieldBroadcast(_ broadcast: HostBroadcast) {
        let active = broadcastLock.nodeWithLock { !broadcastsRetired }
        if active { broadcastContinuation.yield(broadcast) }
    }
    func peerSummaries() async -> [PeerSummary] {
        await node?.peerSummaries(generationID: generationID) ?? []
    }
    var localAddresses: PeerAddresses? {
        get async { await node?.localAddresses(generationID: generationID) }
    }
    func approveMacPairing(deviceID: String, label: String) async -> Bool {
        await node?.requestInboundPairing(
            generationID: generationID,
            deviceID: deviceID,
            label: label) ?? false
    }
    func meshPeersChanged() async {
        guard await node?.serverGenerationIsCurrent(generationID) == true else { return }
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            await node?.nodeMeshPeersChanged(generationID: generationID)
            return
        }
        await node?.refreshPairedDevices(expectedGenerationID: generationID)
        guard await node?.serverGenerationIsCurrent(generationID) == true else { return }
        await compatibilityBridge.meshPeersChanged()
    }
    func meshRoster() async -> MeshRosterPush {
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            return await node?.nodeMeshRoster(generationID: generationID) ?? MeshRosterPush()
        }
        return await compatibilityBridge.meshRoster()
    }
    func mergeMeshRoster(_ push: MeshRosterPush, from deviceID: String) async {
        if await node?.clientGenerationIsNodeOwned(generationID) == true {
            await node?.mergeClientMeshRoster(
                push,
                from: deviceID,
                generationID: generationID)
            return
        }
        await compatibilityBridge.mergeMeshRoster(push, from: deviceID)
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
    func respondToMacPairing(deviceID: String, approve: Bool) async {
        await node?.respondToInboundPairing(
            generationID: generationID,
            deviceID: deviceID,
            approved: approve)
    }

    func receiveTransferOffer(
        _ offer: TransferOffer, from deviceID: String
    ) async -> [HostMsg] {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.receiveTransferOffer(offer, from: deviceID) ?? []
        }
        return await compatibilityBridge.receiveTransferOffer(offer, from: deviceID)
    }
    func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.receiveTransferChunk(chunk) ?? []
        }
        return await compatibilityBridge.receiveTransferChunk(chunk)
    }
    func receiveTransferCommit(_ transferID: String) async -> [HostMsg] {
        if await node?.durabilityIsNodeOwned == true {
            return await node?.receiveTransferCommit(transferID) ?? []
        }
        return await compatibilityBridge.receiveTransferCommit(transferID)
    }
    func receiveTransferCancel(_ transferID: String) async {
        if await node?.durabilityIsNodeOwned == true {
            await node?.receiveTransferCancel(transferID)
            return
        }
        await compatibilityBridge.receiveTransferCancel(transferID)
    }
    func transferSession(_ id: SessionID, to destinationDeviceID: String) async throws {
        if await node?.durabilityIsNodeOwned == true {
            _ = try await node?.transferSession(TransferRequest(
                sessionID: id, destinationDeviceID: destinationDeviceID))
            return
        }
        try await compatibilityBridge.transferSession(id, to: destinationDeviceID)
    }
    func receiveIntelligenceResult(
        _ result: WireIntelligenceResult, from deviceID: String
    ) async {
        await compatibilityBridge.receiveIntelligenceResult(result, from: deviceID)
    }
    func intelligenceWorkerConnected(
        deviceID: String,
        connectionID: String,
        profile: IntelligenceWorkerProfile,
        send: @escaping @Sendable (WireIntelligenceRequest) async -> Void
    ) async {
        await compatibilityBridge.intelligenceWorkerConnected(
            deviceID: deviceID,
            connectionID: connectionID,
            profile: profile,
            send: send)
    }
    func intelligenceWorkerDisconnected(deviceID: String, connectionID: String) async {
        await compatibilityBridge.intelligenceWorkerDisconnected(
            deviceID: deviceID, connectionID: connectionID)
    }
    func receiveCredentialManifest(
        _ manifest: CredentialManifest, from deviceID: String
    ) async {
        await compatibilityBridge.receiveCredentialManifest(manifest, from: deviceID)
    }
    func receiveCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await compatibilityBridge.receiveCredentialProvision(envelope, from: deviceID)
            return
        }
        await node?.hostLandCredentialProvision(
            envelope,
            from: deviceID,
            generationID: generationID)
    }
    func credentialNeed() async -> WireCredentialNeed? {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await compatibilityBridge.credentialNeed()
        }
        return await node?.hostCredentialNeed(generationID: generationID)
    }
    func receiveCredentialRevocation(
        _ tombstones: [CredentialTombstone], from deviceID: String
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await compatibilityBridge.receiveCredentialRevocation(tombstones, from: deviceID)
            return
        }
        await node?.landCredentialRevocation(
            tombstones,
            excluding: deviceID,
            generationID: generationID)
    }
    func credentialTombstones() async -> [CredentialTombstone] {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await compatibilityBridge.credentialTombstones()
        }
        return await node?.hostCredentialTombstones(generationID: generationID) ?? []
    }
    func runnerPoolCredential() async -> WireRunnerPoolCredential? {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await compatibilityBridge.runnerPoolCredential()
        }
        return await node?.hostRunnerPoolCredential(generationID: generationID)
    }
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        try await compatibilityBridge.createProject(request)
    }
    func castTips() async -> [CastTip] { await compatibilityBridge.castTips() }
    func castCatchUp(
        origin: String, channel: String, afterSeq: UInt64
    ) async -> [CastCatchUp] {
        await compatibilityBridge.castCatchUp(
            origin: origin, channel: channel, afterSeq: afterSeq)
    }
    func receiveComposerTyping(_ typing: WireComposerTyping, from deviceID: String) async {
        await compatibilityBridge.receiveComposerTyping(typing, from: deviceID)
    }
    func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String
    ) async -> WireChatStarted {
        await compatibilityBridge.startChatAcknowledged(request, requestID: requestID)
    }
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await compatibilityBridge.beginAgentLogin(request, from: deviceID, send: send)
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
            await compatibilityBridge.deliverAgentLoginCallback(callback)
            return
        }
        await node?.hostDeliverAgentLoginCallback(
            callback,
            generationID: generationID)
    }
    func cancelAgentLogin(requestID: String) async {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            await compatibilityBridge.cancelAgentLogin(requestID: requestID)
            return
        }
        await node?.hostCancelAgentLogin(
            requestID: requestID,
            generationID: generationID)
    }
    func providerAuthStatuses() async -> [WireProviderAuthStatus] {
        guard await node?.clientGenerationIsNodeOwned(generationID) == true else {
            return await compatibilityBridge.providerAuthStatuses()
        }
        return await node?.hostProviderAuthStatuses(generationID: generationID) ?? []
    }
    var syncedSettings: SyncedSettings { get async { await compatibilityBridge.syncedSettings } }
    func updateSyncedSettings(_ settings: SyncedSettings) async {
        await compatibilityBridge.updateSyncedSettings(settings)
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
        clientOwnership == .nodeOwned
            && currentCommittedServer(expectedGenerationID: generationID) != nil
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

private extension WireCapabilities {
    func replacingTransferEnabled(_ enabled: Bool) -> WireCapabilities {
        replacingNodeCapabilities(
            directPathEnabled: canDirectConnect,
            transferEnabled: enabled)
    }

    func replacingNodeCapabilities(
        directPathEnabled: Bool,
        transferEnabled: Bool
    ) -> WireCapabilities {
        WireCapabilities(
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
            canMarkSessionDone: canMarkSessionDone,
            canRouteIntelligence: canRouteIntelligence)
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

    init(
        observation: any HydrangeaHostObservationDelegate,
        control: (any HydrangeaHostControlDelegate)?
    ) {
        self.observation = observation
        self.controlDelegate = control
    }

    /// A full-scope witness populates both halves — identical behavior to the pre-split bridge.
    convenience init(delegate: any HydrangeaHostDelegate) {
        self.init(observation: delegate, control: delegate)
    }

    private func control() throws -> any HydrangeaHostControlDelegate {
        guard let controlDelegate else { throw HydrangeaHostControlUnavailable() }
        return controlDelegate
    }

    var hostInfo: HostInfo { get async { await observation.hostSnapshot().hostInfo } }
    var capabilities: WireCapabilities {
        get async { await observation.hostSnapshot().capabilities }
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
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await control().sendInput(id, input)
    }
    func interrupt(_ id: SessionID) async throws { try await control().interrupt(id) }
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
