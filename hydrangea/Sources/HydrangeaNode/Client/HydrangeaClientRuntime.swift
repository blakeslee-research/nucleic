import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaMirror

/// Permanent transfer transport. It binds directly to the currently committed node client and
/// never calls through the legacy selector helper.
public actor HydrangeaNodeTransferTransport: HydrangeaTransferTransport {
    private struct Generation {
        let id: UInt64
        let runtime: any HydrangeaPeerClientRuntime
    }

    private var generation: Generation?
    private var openGenerations: [String: Generation] = [:]

    public init() {}

    func install(runtime: any HydrangeaPeerClientRuntime, generationID: UInt64) {
        generation = Generation(id: generationID, runtime: runtime)
    }

    func retire(generationID: UInt64) async {
        guard generation?.id == generationID else { return }
        generation = nil
        let retiring = openGenerations.filter { $0.value.id == generationID }
        for (deviceID, generation) in retiring {
            openGenerations[deviceID] = nil
            await generation.runtime.closeTransferChannel(to: deviceID)
        }
    }

    package func openChannel(to deviceID: String) async -> (any TransferChannel)? {
        if let stale = openGenerations.removeValue(forKey: deviceID) {
            await stale.runtime.closeTransferChannel(to: deviceID)
        }
        guard let current = generation else { return nil }
        let peers = await current.runtime.presences()
        guard generation?.id == current.id,
              let peer = peers.first(where: { $0.deviceID == deviceID }),
              peer.connected,
              peer.kind.canOwnSessions,
              peer.canReceiveSessionTransfer,
              await current.runtime.canTransfer(to: deviceID),
              generation?.id == current.id
        else { return nil }
        let channel = await current.runtime.openTransferChannel(to: deviceID)
        guard generation?.id == current.id else {
            if channel != nil { await current.runtime.closeTransferChannel(to: deviceID) }
            return nil
        }
        if channel != nil { openGenerations[deviceID] = current }
        return channel
    }

    package func closeTransferChannel(to deviceID: String) async {
        guard let opened = openGenerations.removeValue(forKey: deviceID) else { return }
        await opened.runtime.closeTransferChannel(to: deviceID)
    }
}

/// Per-client-generation placement evidence. A proof is useful only for the exact source writer
/// and exact pair of manifests in the pin being ranked; any other applied pair for that lane is a
/// proved mismatch, while absence of a lane proof remains unknown.
actor HydrangeaAppliedPinPlacementCache {
    private struct Key: Hashable {
        let hostID: String
        let projectUUID: UUID
    }

    private struct Entry {
        let reply: HydrangeaHeadsReply
        let ingestedAt: Date
    }

    private static let cacheTTL: TimeInterval = 30

    private var replies: [Key: Entry] = [:]

    func ingest(
        _ reply: HydrangeaHeadsReply, from hostID: String, projectUUID: UUID,
        ingestedAt: Date = Date()
    ) {
        replies[Key(hostID: hostID, projectUUID: projectUUID)] = Entry(
            reply: reply, ingestedAt: ingestedAt)
    }

    func states(
        for pin: HydrangeaMaterializationPin, hostIDs: Set<String>, now: Date = Date()
    ) -> [String: MeshDispatchScorer.HeldPinnedState] {
        Dictionary(uniqueKeysWithValues: hostIDs.map { hostID in
            (hostID, Self.state(for: pin, in: freshReply(hostID, pin.projectUUID, now: now)))
        })
    }

    /// Shard residency from the same fresh replies `states` reads: the heads a host reported are
    /// heads it advanced only after a full closure audit, so they say what is already local there.
    func residencies(
        for pin: HydrangeaMaterializationPin, hostIDs: Set<String>, now: Date = Date()
    ) -> [String: MeshDispatchScorer.ShardResidency] {
        Dictionary(uniqueKeysWithValues: hostIDs.map { hostID in
            let reply = freshReply(hostID, pin.projectUUID, now: now)
            return (hostID, reply.map { pin.shardResidency(in: $0.heads) } ?? .unknown)
        })
    }

    private func freshReply(
        _ hostID: String, _ projectUUID: UUID, now: Date
    ) -> HydrangeaHeadsReply? {
        guard let entry = replies[Key(hostID: hostID, projectUUID: projectUUID)],
              now >= entry.ingestedAt,
              now.timeIntervalSince(entry.ingestedAt) < Self.cacheTTL
        else { return nil }
        return entry.reply
    }

    static func state(
        for pin: HydrangeaMaterializationPin, in reply: HydrangeaHeadsReply?
    ) -> MeshDispatchScorer.HeldPinnedState {
        guard let reply else { return .unknown }
        let laneProofs = reply.appliedProjectPins.filter {
            $0.sourceProjectUUID == pin.projectUUID
                && $0.writerDeviceID == pin.history.writerDeviceID
                && pin.rootCheckout.writerDeviceID == pin.history.writerDeviceID
        }
        guard !laneProofs.isEmpty else { return .unknown }
        let applied = laneProofs.contains {
            $0.historyManifestID == pin.history.manifestID
                && $0.rootCheckoutManifestID == pin.rootCheckout.manifestID
        }
        func claims(_ pinned: HydrangeaPinnedHead) -> Bool {
            reply.heads.contains {
                $0.key.projectUUID == pinned.projectUUID
                    && $0.key.stream == pinned.stream
                    && $0.key.sessionID == nil
                    && $0.ownerDeviceID == pinned.writerDeviceID
                    && $0.manifestID == pinned.manifestID
                    && $0.ownerGeneration == pinned.ownerGeneration
                    && $0.snapshotSeq == pinned.snapshotSeq
                    && ($0.keyGeneration ?? 1) == (pinned.keyGeneration ?? 1)
            }
        }
        return applied && claims(pin.history) && claims(pin.rootCheckout)
            ? .complete : .incomplete
    }
}

private enum HydrangeaAppliedPinProbe: Sendable {
    case reply(hostID: String, HydrangeaHeadsReply?)
    case deadline
}

/// The node-facing subset of `PeerClient`. Keeping the concrete actor behind this seam lets the
/// portable lifecycle tests suspend handler installation, start, and outbound pairing without
/// loading Network.framework or exposing a lifecycle-capable client to the app.
protocol HydrangeaPeerClientRuntime: Sendable {
    /// A requirement (not only an extension default) so the live runtime's answer is dispatched
    /// through `any HydrangeaPeerClientRuntime`.
    func bridgeUplink() async -> (any BridgeUplink)?
    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async
    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async
    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async
    /// Installs the responder for a `credentialNeeded` that arrived on an authenticated channel:
    /// it is handed the pin-verified device ID and that peer's locally pinned kind, so it can seal
    /// a recipient-restricted kind (Hydrangea project keys). Defaulted to a no-op so a runtime
    /// double that only wires `setCredentialHandlers` keeps the identity-free behaviour — which
    /// seals no restricted kind (slice-4 §3.3).
    func setAuthenticatedCredentialSealHandler(
        _ handler: @escaping @Sendable (
            WireCredentialNeed, String, PeerKind
        ) async -> SealedCredentialEnvelope?
    ) async
    /// Installs the lander for a `credentialUpdate` that arrived on an authenticated channel: it is
    /// handed the pin-verified device ID and that peer's locally pinned kind, so it can land a kind
    /// whose aggregate is keyed by its producer, or restricted to one class of producer (Hydrangea
    /// project keys, to an exact `.mac`). Defaulted to a no-op so a runtime double that only wires
    /// `setCredentialHandlers` keeps the identity-free behaviour — which lands no such kind
    /// (slice-4 §3.2, §6.3).
    func setAuthenticatedCredentialUpdateHandler(
        _ handler: @escaping @Sendable (SealedCredentialEnvelope, String, PeerKind) async -> Void
    ) async
    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async
    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async
    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async
    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async
    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async
    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async

    func setLocalAddresses(_ addresses: PeerAddresses?) async
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]>
    func stop() async
    func presences() async -> [PeerClient.PeerPresence]
    func lockAuthorityConnection(to deviceID: String) async -> PeerClient.LockAuthorityConnection
    func reconcile() async
    func pair(with code: String) async throws -> PeerClient.PeerPresence
    /// Pairing that may ask for guest grants (tenancy plan §4). Defaulted: a runtime that cannot
    /// carry them throws rather than pairing as if none were requested.
    func pair(
        with code: String, requestedGrants: [DeviceGrant]?, requireGuestHolder: Bool
    ) async throws -> PeerClient.PeerPresence
    /// Where a grant the host returns in `Welcome.grant` lands (grant, host device ID). Defaulted
    /// to a no-op for runtime doubles.
    func setReceivedGrantHandler(_ handler: (@Sendable (GuestGrant, String) async -> Void)?) async
    func pushRoster(_ push: MeshRosterPush) async
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async
    /// Track V wave V2: sends `.credentialProvision` carrying vault records to one connected host
    /// (`PeerClient.pushCredentialProvision`). Defaulted to false (nothing sent) for doubles.
    func pushCredentialProvision(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool
    /// Track V wave V2: whether the host's live Welcome advertised `canHoldVaultEntries`
    /// (`PeerClient.peerAdvertisesVaultEntries`). Defaulted to false (fail closed) for doubles.
    func peerAdvertisesVaultEntries(_ deviceID: String) async -> Bool
    /// Track V wave V3: whether the host's live Welcome advertised `canHostVaultExecutors`
    /// (`PeerClient.peerHostsVaultExecutors`). Defaulted to false (fail closed) for doubles.
    func peerHostsVaultExecutors(_ deviceID: String) async -> Bool
    func networkPathChanged() async

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate>
    func closeRemoteSession() async
    /// Tenancy T4: unsubscribes one open remote session and leaves every other one alone
    /// (`PeerClient.closeRemoteSession(_:on:)`). Defaulted to a no-op for runtime doubles.
    func closeRemoteSession(_ sessionID: SessionID, on deviceID: String) async
    /// Tenancy T4: the host's diff for one session (`PeerClient.fetchDiff`). Defaulted to
    /// `.notConnected` for runtime doubles.
    func fetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration
    ) async -> PeerDiffResult
    func openLiveView(
        namespace: String,
        sessionID: SessionID?,
        params: JSONValue,
        resume: LiveViewResume?,
        paused: Bool,
        on deviceID: String
    ) async throws -> LiveView
    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async -> SyncClient.SendResult
    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async -> SyncClient.SendResult
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult
    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate>
    func canTransfer(to deviceID: String) async -> Bool
    func openTransferChannel(
        to deviceID: String
    ) async -> (any TransferChannel)?
    func closeTransferChannel(to deviceID: String) async
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]?
    func fetchHydrangeaHeadsReply(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> HydrangeaHeadsReply?
    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data]
    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data]
    /// A bounded head's full retained-root list from the peer's `org.hydrangea.retention.roots`
    /// view (`PeerClient.fetchHydrangeaRetainedRoots`). Defaulted to nil for runtime doubles.
    func fetchHydrangeaRetainedRoots(
        for head: HydrangeaHead,
        known: [HydrangeaRetainedRestoreRoot],
        from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]?
    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome?
    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool
    func refreshAfterWake(reconnectStaleTransports: Bool) async

    /// Live lanes (B5 M1): where peers' `laneFrame`s land, and the two follower verbs. Both sends
    /// answer false when the peer cannot serve lanes now (offline, no `canFollowLanes`, relay).
    func setLaneFrameHandler(_ handler: (@Sendable (LaneFrame, String) async -> Void)?) async
    func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool
    func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool
    /// B9 W4: announces an in-place lane role switch; false when the peer does not take one now
    /// (no `canSwitchLaneRoles`, offline, relay), so the follower drops and reopens instead.
    func sendLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, to deviceID: String) async -> Bool
    /// B9: whether the peer's last Welcome advertised `canServeLaneMirrors`; nil when none is held.
    func peerServesLaneMirrors(_ deviceID: String) async -> Bool?
    /// Track S: whether the peer's last Welcome advertised `canShareState`; nil when none is held.
    func peerSharesState(_ deviceID: String) async -> Bool?
    /// OPT-1.5: whether the peer's CURRENT connection's Welcome set `canTryAcquireLocks`: true,
    /// false, or nil when there is no live connection (nothing may be concluded). Defaulted nil.
    func peerTriesLocks(_ deviceID: String) async -> Bool?
    /// OPT-1.5: the batched, non-waiting lock request (`PeerClient.hydrangeaLockTryAcquire`).
    /// Defaulted nil for runtime doubles: never a grant.
    func hydrangeaLockTryAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        authorityEpoch: UInt64?, from deviceID: String
    ) async -> HydrangeaLockTryDecision?
}

extension HydrangeaPeerClientRuntime {
    /// Runtimes that cannot say why an acquire went unanswered (test fixtures) report no peer.
    func lockAuthorityConnection(to deviceID: String) async -> PeerClient.LockAuthorityConnection {
        .unknownPeer
    }

    /// The outbound client the node's host bridges through (HYDRANGEA_BRIDGED_DIRECT_PLAN.md
    /// §3.3). Runtimes without a real `PeerClient` (test fixtures) bridge nothing.
    func bridgeUplink() async -> (any BridgeUplink)? { nil }
}

extension HydrangeaPeerClientRuntime {
    func pair(
        with code: String, requestedGrants: [DeviceGrant]?, requireGuestHolder: Bool
    ) async throws -> PeerClient.PeerPresence {
        guard requestedGrants?.isEmpty ?? true, !requireGuestHolder else {
            throw PeerPairError.hostCannotHoldGuests
        }
        return try await pair(with: code)
    }

    func setReceivedGrantHandler(
        _ handler: (@Sendable (GuestGrant, String) async -> Void)?
    ) async {}
}

extension HydrangeaPeerClientRuntime {
    func setLaneFrameHandler(_ handler: (@Sendable (LaneFrame, String) async -> Void)?) async {}
    func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool { false }
    func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool { false }
    func sendLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, to deviceID: String) async -> Bool {
        false
    }
    func peerServesLaneMirrors(_ deviceID: String) async -> Bool? { nil }
    func peerSharesState(_ deviceID: String) async -> Bool? { nil }
    func peerTriesLocks(_ deviceID: String) async -> Bool? { nil }
    func hydrangeaLockTryAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        authorityEpoch: UInt64?, from deviceID: String
    ) async -> HydrangeaLockTryDecision? { nil }
}

// Track V wave V2: fail closed for runtime doubles; nothing vault is pushed to a host, and no host
// is taken to hold vault entries.
extension HydrangeaPeerClientRuntime {
    func pushCredentialProvision(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        false
    }
    func peerAdvertisesVaultEntries(_ deviceID: String) async -> Bool { false }
    func peerHostsVaultExecutors(_ deviceID: String) async -> Bool { false }
}

extension HydrangeaPeerClientRuntime {
    func setAuthenticatedCredentialSealHandler(
        _ handler: @escaping @Sendable (
            WireCredentialNeed, String, PeerKind
        ) async -> SealedCredentialEnvelope?
    ) async {}

    func setAuthenticatedCredentialUpdateHandler(
        _ handler: @escaping @Sendable (SealedCredentialEnvelope, String, PeerKind) async -> Void
    ) async {}

    func fetchHydrangeaHeadsReply(
        projectUUID: UUID?, from deviceID: String
    ) async -> HydrangeaHeadsReply? {
        guard let heads = await fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
        else { return nil }
        return HydrangeaHeadsReply(requestID: "", heads: heads)
    }

    func fetchHydrangeaRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot], from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? { nil }

    func openLiveView(
        namespace: String,
        sessionID: SessionID?,
        params: JSONValue,
        resume: LiveViewResume?,
        paused: Bool,
        on deviceID: String
    ) async throws -> LiveView {
        throw WireError(code: .unsupported, message: "live views unavailable")
    }
}

// Tenancy T4: a runtime double that does not script the view layer's calls closes nothing and
// answers every diff `.notConnected`.
extension HydrangeaPeerClientRuntime {
    func closeRemoteSession(_ sessionID: SessionID, on deviceID: String) async {}

    func fetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration
    ) async -> PeerDiffResult { .notConnected }
}

private struct HydrangeaLivePeerClientRuntime: HydrangeaPeerClientRuntime {
    let client: PeerClient

    func bridgeUplink() async -> (any BridgeUplink)? { client }

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async { await client.setMeshRosterHandler(handler) }

    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async { await client.setRunnerPoolCredentialHandler(handler) }

    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async {
        await client.setCredentialHandlers(
            manifest: manifest,
            seal: seal,
            landUpdate: landUpdate,
            landRevocation: landRevocation)
    }

    func setAuthenticatedCredentialSealHandler(
        _ handler: @escaping @Sendable (
            WireCredentialNeed, String, PeerKind
        ) async -> SealedCredentialEnvelope?
    ) async { await client.setAuthenticatedCredentialSealHandler(handler) }

    func setAuthenticatedCredentialUpdateHandler(
        _ handler: @escaping @Sendable (SealedCredentialEnvelope, String, PeerKind) async -> Void
    ) async { await client.setAuthenticatedCredentialUpdateHandler(handler) }

    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async { await client.setIntelligenceExecutor(handler) }

    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async { await client.setCastHandlers(cursors: cursors, ingest: ingest) }

    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async { await client.setRevertHandler(handler) }

    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async { await client.setChatStartedHandler(handler) }

    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async { await client.setProjectCreatedHandler(handler) }

    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async { await client.setAppMessageHandler(handler) }

    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        await client.setLocalAddresses(addresses)
    }
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> { await client.start() }
    func stop() async { await client.stop() }
    func presences() async -> [PeerClient.PeerPresence] { await client.presences() }
    func lockAuthorityConnection(to deviceID: String) async -> PeerClient.LockAuthorityConnection {
        await client.lockAuthorityConnection(to: deviceID)
    }
    func reconcile() async { await client.reconcile() }
    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        try await client.pair(with: code)
    }
    func pair(
        with code: String, requestedGrants: [DeviceGrant]?, requireGuestHolder: Bool
    ) async throws -> PeerClient.PeerPresence {
        try await client.pair(
            with: code, requestedGrants: requestedGrants,
            requireGuestHolder: requireGuestHolder)
    }
    func setReceivedGrantHandler(
        _ handler: (@Sendable (GuestGrant, String) async -> Void)?
    ) async { await client.setReceivedGrantHandler(handler) }
    func pushRoster(_ push: MeshRosterPush) async { await client.pushRoster(push) }
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        await client.pushCredentialRevocation(tombstones)
    }
    func pushCredentialProvision(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        await client.pushCredentialProvision(envelope, to: deviceID)
    }
    func peerAdvertisesVaultEntries(_ deviceID: String) async -> Bool {
        await client.peerAdvertisesVaultEntries(deviceID)
    }
    func peerHostsVaultExecutors(_ deviceID: String) async -> Bool {
        await client.peerHostsVaultExecutors(deviceID)
    }
    func networkPathChanged() async { await client.networkPathChanged() }

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await client.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
    }
    func closeRemoteSession() async { await client.closeRemoteSession() }
    func closeRemoteSession(_ sessionID: SessionID, on deviceID: String) async {
        await client.closeRemoteSession(sessionID, on: deviceID)
    }
    func openLiveView(
        namespace: String,
        sessionID: SessionID?,
        params: JSONValue,
        resume: LiveViewResume?,
        paused: Bool,
        on deviceID: String
    ) async throws -> LiveView {
        try await client.openLiveView(
            namespace: namespace, sessionID: sessionID, params: params, resume: resume,
            paused: paused, on: deviceID)
    }
    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        await client.sendRemoteInput(input, to: sessionID, on: deviceID)
    }
    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        await client.respondRemoteApproval(id, decision, on: deviceID)
    }
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        await client.sendCommand(message, to: deviceID)
    }
    func setLaneFrameHandler(_ handler: (@Sendable (LaneFrame, String) async -> Void)?) async {
        await client.setLaneFrameHandler(handler)
    }
    func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool {
        await client.sendLaneFollow(request, to: deviceID)
    }
    func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool {
        await client.sendLaneAck(ack, to: deviceID)
    }
    func sendLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, to deviceID: String) async -> Bool {
        await client.sendLaneRoleSwitch(roleSwitch, to: deviceID)
    }
    func peerServesLaneMirrors(_ deviceID: String) async -> Bool? {
        await client.canServeLaneMirrors(on: deviceID)
    }
    func peerSharesState(_ deviceID: String) async -> Bool? {
        await client.canShareState(on: deviceID)
    }
    func peerTriesLocks(_ deviceID: String) async -> Bool? {
        await client.canTryAcquireLocks(on: deviceID)
    }
    func hydrangeaLockTryAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        authorityEpoch: UInt64?, from deviceID: String
    ) async -> HydrangeaLockTryDecision? {
        await client.hydrangeaLockTryAcquire(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID, paths: paths,
            authorityEpoch: authorityEpoch, from: deviceID)
    }
    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await client.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }
    func fetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration
    ) async -> PeerDiffResult {
        await client.fetchDiff(sessionID, on: deviceID, timeout: timeout)
    }
    func canTransfer(to deviceID: String) async -> Bool {
        await client.canTransfer(to: deviceID)
    }
    func openTransferChannel(
        to deviceID: String
    ) async -> (any TransferChannel)? {
        await client.openTransferChannel(to: deviceID)
    }
    func closeTransferChannel(to deviceID: String) async {
        await client.closeTransferChannel(to: deviceID)
    }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { await client.setHydrangeaHeadObserver(observer) }
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        await client.fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaHeadsReply(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> HydrangeaHeadsReply? {
        await client.fetchHydrangeaHeadsReply(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaManifests(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaShards(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot], from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        await client.fetchHydrangeaRetainedRoots(for: head, known: known, from: deviceID)
    }
    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await client.hydrangeaLockAcquire(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            from: deviceID,
            onQueued: onQueued)
    }
    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool {
        await client.hydrangeaLockRelease(
            projectUUID: projectUUID,
            domainRef: domainRef,
            sessionID: sessionID,
            paths: paths,
            requiredHeads: requiredHeads,
            from: deviceID)
    }
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        await client.refreshAfterWake(reconnectStaleTransports: reconnectStaleTransports)
    }
}

/// What one ranking pass learned from candidates' own heads replies for a pin: the applied-pin
/// proof (who has it checked out) and shard residency (who already holds its content).
public struct HydrangeaPinPlacementEvidence: Sendable, Equatable {
    public var held: [String: MeshDispatchScorer.HeldPinnedState] = [:]
    public var residency: [String: MeshDispatchScorer.ShardResidency] = [:]

    public init(
        held: [String: MeshDispatchScorer.HeldPinnedState] = [:],
        residency: [String: MeshDispatchScorer.ShardResidency] = [:]
    ) {
        self.held = held
        self.residency = residency
    }
}

extension HydrangeaNode {
    /// Fold receiver-authored heads replies into the placement facts: applied-pin proofs and shard
    /// residency both come from the one reply. Only hosts with no fresh reply are probed, and one
    /// three-second deadline covers the whole pass so ranking cannot fan latency out with the
    /// number of candidates.
    public func pinPlacementEvidence(
        for pin: HydrangeaMaterializationPin, hostIDs: Set<String>
    ) async -> HydrangeaPinPlacementEvidence {
        guard let committed = currentCommittedClient() else { return .init() }
        let cache = committed.appliedPinPlacementCache
        func evidence() async -> HydrangeaPinPlacementEvidence {
            HydrangeaPinPlacementEvidence(
                held: await cache.states(for: pin, hostIDs: hostIDs),
                residency: await cache.residencies(for: pin, hostIDs: hostIDs))
        }
        let states = await cache.states(for: pin, hostIDs: hostIDs)
        let unknownHosts = hostIDs.filter { states[$0] == .unknown }
        guard !unknownHosts.isEmpty else { return await evidence() }

        await withTaskGroup(of: HydrangeaAppliedPinProbe.self) { group in
            for hostID in unknownHosts {
                group.addTask {
                    .reply(
                        hostID: hostID,
                        await committed.runtime.fetchHydrangeaHeadsReply(
                            projectUUID: pin.projectUUID, from: hostID))
                }
            }
            group.addTask {
                do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                catch { return .deadline }
                return .deadline
            }

            var repliesRemaining = unknownHosts.count
            while let result = await group.next() {
                switch result {
                case .deadline:
                    group.cancelAll()
                    return
                case .reply(let hostID, let reply):
                    repliesRemaining -= 1
                    if let reply {
                        await committed.appliedPinPlacementCache.ingest(
                            reply, from: hostID, projectUUID: pin.projectUUID)
                    }
                    if repliesRemaining == 0 {
                        group.cancelAll()
                        return
                    }
                }
            }
        }
        guard currentCommittedClient(expectedGenerationID: committed.generationID) != nil
        else { return .init() }
        return await evidence()
    }
}

/// Async factory by design: node tests can suspend construction to exercise stop/start races.
struct HydrangeaPeerRuntimeFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config
    ) async throws -> any HydrangeaPeerClientRuntime
    private var makeLiveRuntime: (@Sendable (
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config,
        _ storageAdvertisement: @escaping @Sendable () async -> WireHydrangeaStoragePresence?,
        _ pathHeartbeat: PeerClient.PathHeartbeatConfig?
    ) async throws -> any HydrangeaPeerClientRuntime)?

    init(_ makeRuntime: @escaping @Sendable (
        UInt64, DeviceIdentity, any PairedDeviceStore, (any PeerDiscovery)?, PeerClient.Config
    ) async throws -> any HydrangeaPeerClientRuntime) {
        self.makeRuntime = makeRuntime
        self.makeLiveRuntime = nil
    }

    private init(live makeLiveRuntime: @escaping @Sendable (
        UInt64, DeviceIdentity, any PairedDeviceStore, (any PeerDiscovery)?, PeerClient.Config,
        @escaping @Sendable () async -> WireHydrangeaStoragePresence?,
        PeerClient.PathHeartbeatConfig?
    ) async throws -> any HydrangeaPeerClientRuntime) {
        self.makeRuntime = { generationID, identity, store, discovery, config in
            try await makeLiveRuntime(generationID, identity, store, discovery, config, { nil }, nil)
        }
        self.makeLiveRuntime = makeLiveRuntime
    }

    func makeRuntimeWithStorageAdvertisement(
        _ generationID: UInt64,
        _ identity: DeviceIdentity,
        _ store: any PairedDeviceStore,
        _ discovery: (any PeerDiscovery)?,
        _ config: PeerClient.Config,
        storageAdvertisement: @escaping @Sendable () async -> WireHydrangeaStoragePresence?,
        pathHeartbeat: PeerClient.PathHeartbeatConfig? = nil
    ) async throws -> any HydrangeaPeerClientRuntime {
        guard let makeLiveRuntime else {
            return try await makeRuntime(generationID, identity, store, discovery, config)
        }
        return try await makeLiveRuntime(
            generationID, identity, store, discovery, config, storageAdvertisement, pathHeartbeat)
    }

    static let live = HydrangeaPeerRuntimeFactory(live: {
        _, identity, store, discovery, config, storageAdvertisement, pathHeartbeat in
        let client = PeerClient(
            identity: identity,
            store: store,
            dialer: MacPeerDialer(),
            config: config,
            discovery: discovery,
            rendezvousDiscovery:
                (discovery as? any HydrangeaLANDiscoveryRuntime)?.rendezvousDiscovery,
            storageAdvertisement: storageAdvertisement)
        // B4: LAN pong timing for the sub-second tier; relay and tailnet paths are never probed.
        await client.setPathHeartbeat(pathHeartbeat)
        return HydrangeaLivePeerClientRuntime(client: client)
    })
}

protocol HydrangeaLANDiscoveryRuntime: PeerLANBrowsing, PeerDiscovery {
    var rendezvousDiscovery: HydrangeaRendezvousDiscovery? { get }
    func start() async
    func stop() async
    func restart() async
}

extension HydrangeaLANDiscoveryRuntime {
    var rendezvousDiscovery: HydrangeaRendezvousDiscovery? { nil }

    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        guard let endpoint = await endpoint(forFingerprint: fingerprint) else { return [] }
        return [endpoint]
    }

    func restart() async {
        await stop()
        await start()
    }
}

private final class HydrangeaLiveLANDiscoveryRuntime: HydrangeaLANDiscoveryRuntime,
    @unchecked Sendable
{
    #if canImport(Network)
    private let browser: LANBrowser
    private let wideArea: WideAreaDiscovery?
    #endif
    let rendezvousDiscovery: HydrangeaRendezvousDiscovery?
    private let aggregator: PeerDiscoveryAggregator

    init(
        domains: [String] = DiscoveryDomainConfiguration.resolveDomains(),
        rendezvousClient: HydrangeaRendezvousClient = HydrangeaRendezvousClient()
    ) {
        let rendezvous = HydrangeaRendezvousDiscovery(client: rendezvousClient)
        self.rendezvousDiscovery = rendezvous
        #if canImport(Network)
        let browser = LANBrowser()
        let wideArea = domains.isEmpty ? nil : WideAreaDiscovery(domains: domains)
        self.browser = browser
        self.wideArea = wideArea
        var sources: [any PeerDiscovery] = [browser]
        if let wideArea { sources.append(wideArea) }
        sources.append(rendezvous)
        #else
        _ = domains
        let sources: [any PeerDiscovery] = [rendezvous]
        #endif
        self.aggregator = PeerDiscoveryAggregator(
            sources: sources,
            sourceDeadline: .seconds(2.5))
    }

    func start() async {
        #if canImport(Network)
        browser.start()
        wideArea?.start()
        #endif
    }
    func stop() async {
        #if canImport(Network)
        browser.stop()
        wideArea?.stop()
        #endif
    }
    func restart() async {
        #if canImport(Network)
        browser.restart()
        wideArea?.restart()
        #endif
    }
    func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        await endpoints(forFingerprint: fingerprint).first
    }
    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        await aggregator.endpoints(forFingerprint: fingerprint)
    }
}

/// Async factory by design: tests can hold discovery creation at a deterministic suspension point.
struct HydrangeaLANDiscoveryFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64
    ) async -> (any HydrangeaLANDiscoveryRuntime)?

    static let live = HydrangeaLANDiscoveryFactory { _ in
        HydrangeaLiveLANDiscoveryRuntime()
    }
}

protocol HydrangeaPathMonitorRuntime: Sendable {
    func start() async
    func stop() async
}

#if canImport(Network)
private final class HydrangeaLivePathMonitorRuntime: HydrangeaPathMonitorRuntime,
    @unchecked Sendable
{
    private let monitor: MeshPathMonitor
    init(onChange: @escaping @Sendable () -> Void) {
        monitor = MeshPathMonitor(onChange: onChange)
    }
    func start() async { monitor.start() }
    func stop() async { monitor.stop() }
}
#endif

/// Async factory by design: tests can suspend path-monitor creation independently of the client.
struct HydrangeaPathMonitorFactory: Sendable {
    var makeRuntime: @Sendable (
        _ generationID: UInt64,
        _ onChange: @escaping @Sendable () -> Void
    ) async -> (any HydrangeaPathMonitorRuntime)?

    static let live = HydrangeaPathMonitorFactory { _, onChange in
        #if canImport(Network)
        HydrangeaLivePathMonitorRuntime(onChange: onChange)
        #else
        nil
        #endif
    }
}

/// Private app migration ports for data ownership that intentionally remains outside 2b.
public protocol HydrangeaNodeCastMigrationPort: Sendable {
    func subscriptionCursors() async -> [CastCursor]
    func runnerPresenceSnapshot() async -> [String: RunnerPresence]
    /// The same snapshot with the store's own read time (the SQL inside its read closure) split
    /// out, so the launch laps can tell the store from the wait for its executor.
    func runnerPresenceSnapshotTimed() async -> HydrangeaRunnerPresenceSeedRead
    /// The launch seed's read, started SYNCHRONOUSLY by the caller and delivered by `deliver`
    /// (called exactly once, from whatever thread finished the read, so it must only stamp and
    /// hand off). A port over a store with its own reader queue starts the read on that queue at
    /// the call, so a cooperative pool saturated by other launch work (the 1037 durability pass:
    /// 17.5 s for a 0 ms SQL) delays neither the read nor its stamps. The default falls back to a
    /// detached `runnerPresenceSnapshotTimed()`, whose `enteredAt` is the task body starting.
    func runnerPresenceSnapshotOnReaderQueue(
        deliver: @escaping @Sendable (HydrangeaRunnerPresenceSeedRead) -> Void)
    func publishRunnerPresence(_ presence: RunnerPresence) async
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext]
    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async
    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async
}

/// What the launch-time runner-presence read returned: the cards, and how long the store spent
/// reading them (`nil` when the port cannot tell, in which case the node counts the whole call
/// as the read).
public struct HydrangeaRunnerPresenceSeedRead: Sendable {
    public var presence: [String: RunnerPresence]
    public var sqlMilliseconds: Int?
    /// When the store's read body began running on its reader queue (`nil` when the port cannot
    /// tell): the laps' `acquire` is the time from the synchronous kick returning to this (the
    /// dispatch and the reader acquisition; for the default port, the detached task starting).
    public var enteredAt: ContinuousClock.Instant?
    /// When the read was handed back, stamped on the store's own thread before the cooperative
    /// hop to the node (`nil` when the port cannot tell): the hop is measured from here.
    public var deliveredAt: ContinuousClock.Instant?

    public init(
        presence: [String: RunnerPresence], sqlMilliseconds: Int?,
        enteredAt: ContinuousClock.Instant? = nil, deliveredAt: ContinuousClock.Instant? = nil
    ) {
        self.presence = presence
        self.sqlMilliseconds = sqlMilliseconds
        self.enteredAt = enteredAt
        self.deliveredAt = deliveredAt
    }
}

extension HydrangeaNodeCastMigrationPort {
    /// A port that cannot time its store reports `nil`; the node then counts the whole call.
    public func runnerPresenceSnapshotTimed() async -> HydrangeaRunnerPresenceSeedRead {
        HydrangeaRunnerPresenceSeedRead(
            presence: await runnerPresenceSnapshot(), sqlMilliseconds: nil)
    }

    /// Default: the detached timed read, delivered when it returns. The pool is needed to START
    /// it, so `enteredAt` (unless the port's own timed read reports one) is the task body running.
    public func runnerPresenceSnapshotOnReaderQueue(
        deliver: @escaping @Sendable (HydrangeaRunnerPresenceSeedRead) -> Void
    ) {
        Task.detached(priority: .userInitiated) {
            let entered = ContinuousClock.now
            var read = await self.runnerPresenceSnapshotTimed()
            read.enteredAt = read.enteredAt ?? entered
            read.deliveredAt = read.deliveredAt ?? ContinuousClock.now
            deliver(read)
        }
    }
}

public protocol HydrangeaNodeRevertMigrationPort: Sendable {
    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async
}

private struct HydrangeaNoopNodeCastMigrationPort: HydrangeaNodeCastMigrationPort {
    func subscriptionCursors() async -> [CastCursor] { [] }
    func runnerPresenceSnapshot() async -> [String: RunnerPresence] { [:] }
    func publishRunnerPresence(_ presence: RunnerPresence) async {}
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] { [] }
    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async {}
    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {}
}

private struct HydrangeaNoopNodeRevertMigrationPort: HydrangeaNodeRevertMigrationPort {
    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async {}
}

public struct HydrangeaNodeClientDependencies: Sendable {
    var peerRuntimeFactory: HydrangeaPeerRuntimeFactory = .live
    var discoveryFactory: HydrangeaLANDiscoveryFactory = .live
    var pathMonitorFactory: HydrangeaPathMonitorFactory = .live
    public var intelligenceProfile: IntelligenceWorkerProfile?
    public var castMigrationPort: any HydrangeaNodeCastMigrationPort =
        HydrangeaNoopNodeCastMigrationPort()
    public var revertMigrationPort: any HydrangeaNodeRevertMigrationPort =
        HydrangeaNoopNodeRevertMigrationPort()
    /// Borrowed, never constructed (HYDRANGEA_SDK_DESIGN §3.2): the app owns the single
    /// `TranscriptMirrorStore` for the process lifetime and hands it in only when the node is to
    /// own mirroring. `nil` — the default — means no mirror policy is constructed for the
    /// generation at all, so mirroring stays exactly where it is.
    public var mirrorStore: TranscriptMirrorStore?

    public static let live = HydrangeaNodeClientDependencies()
}
