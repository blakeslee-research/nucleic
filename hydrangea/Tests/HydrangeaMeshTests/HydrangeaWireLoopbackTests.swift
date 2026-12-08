import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaCore

/// HYDRANGEA_SHARDING §15 phase 3 (wire half): the Hydrangea verbs served end-to-end through a real
/// `SyncHost`/`SyncClient` pair over an in-memory pipe — heads, per-id manifest replies, and
/// the §8.3 shard ack window (the server must never exceed 4 un-acked data frames).
@Suite("Hydrangea wire loopback", .serialized)
struct HydrangeaWireLoopbackTests {
    private let projectUUID = UUID(uuidString: "AB12CD34-EF56-4781-9ABC-DEF123456789")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))

    private func makeStore() throws -> HydrangeaShardStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
    }

    /// Pair a Hydrangea-serving host with a raw client (manual verbs — so ack behavior is ours
    /// to control in the window test).
    private func makePaired(
        store: HydrangeaShardStore, lockManager: HydrangeaLockManager? = nil,
        clientCaps: WireClientCapabilities? = nil
    ) async throws -> (client: SyncClient, recorder: EventRecorder) {
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true),
            hydrangeaStore: store, lockManager: lockManager)
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac", clientCaps: clientCaps)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (client, recorder)
    }

    @Test func legacyClientGetsOnlyItsWriterLaneAndStrippedCompatibilityHeads() async throws {
        let heads = writerProjectionHeads()
        let bridge = WriterHeadsBridge(heads: heads)
        let (_, client, recorder) = try await makePaired(
            bridge: bridge,
            clientCaps: WireClientCapabilities(canMirrorHydrangea: true))

        await client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "writers-old", projectUUID: projectUUID)))
        let event = await recorder.waitFor {
            if case .hydrangeaHeads(let reply) = $0 { return reply.requestID == "writers-old" }
            return false
        }
        guard case .hydrangeaHeads(let reply) = event else { return }
        #expect(reply.heads.map(\.manifestID) == ["session", "own"])
        #expect(reply.heads.allSatisfy { $0.ownerDeviceID == nil && $0.keyGeneration == nil })
        #expect(reply.heads[0].keyMissing)
        #expect(reply.heads[0].retention == heads[0].retention)
        #expect(reply.heads[1].keyMissing)
        #expect(reply.heads[1].retention == heads[1].retention)
    }

    /// §7.1: applied-pin proof rides the heads reply, and it is the *serving* site that decides —
    /// `ConnectionHandler` asks the host bridge, which answers only for markers whose promised
    /// objects it just re-proved. A host with nothing proved sends no field at all, which is what
    /// keeps the reply byte-identical to the legacy one.
    @Test func headsRepliesCarryOnlyProvedAppliedPins() async throws {
        let heads = writerProjectionHeads()
        let pin = HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: "local"), sourceProjectUUID: projectUUID,
            writerDeviceID: "mirror-1", historyManifestID: "own",
            rootCheckoutManifestID: "own-root")
        let foreign = HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: "other"), sourceProjectUUID: UUID(),
            writerDeviceID: "mirror-1", historyManifestID: "other",
            rootCheckoutManifestID: "other-root")

        func reply(
            _ bridge: WriterHeadsBridge, requestID: String
        ) async throws -> HydrangeaHeadsReply? {
            let (_, client, recorder) = try await makePaired(
                bridge: bridge,
                clientCaps: WireClientCapabilities(
                    canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
            await client.send(.fetchHydrangeaHeads(
                HydrangeaHeadsFetch(requestID: requestID, projectUUID: projectUUID)))
            let event = await recorder.waitFor {
                if case .hydrangeaHeads(let reply) = $0 { return reply.requestID == requestID }
                return false
            }
            guard case .hydrangeaHeads(let reply) = event else { return nil }
            return reply
        }

        let proved = try #require(await reply(
            WriterHeadsBridge(heads: heads, appliedPins: [pin, foreign]),
            requestID: "pins-proved"))
        // Scoped to the requested project, and never inferred from the mirrored heads beside it.
        #expect(proved.appliedProjectPins == [pin])
        #expect(proved.heads == heads)

        let unproved = try #require(await reply(
            WriterHeadsBridge(heads: heads), requestID: "pins-unproved"))
        #expect(unproved.appliedProjectPins.isEmpty)
        #expect(unproved.heads == heads)

        // Absent means absent on the wire too: the reply a host with no proof sends encodes
        // exactly as the pre-§7.1 reply did.
        let legacy = HydrangeaHeadsReply(requestID: "pins-unproved", heads: heads)
        #expect(try CBOREncoder().encode(unproved) == (try CBOREncoder().encode(legacy)))
        #expect(try CBOREncoder().encode(proved) != (try CBOREncoder().encode(legacy)))
    }

    private func writerProjectionHeads() -> [HydrangeaHead] {
        let knownEmpty = HydrangeaHeadRetention(retainedRestoreRoots: [])
        let writerKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        return [
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: projectUUID, stream: .history, sessionID: "session-1"),
                manifestID: "session", ownerGeneration: 7, snapshotSeq: 8,
                keyMissing: true, retention: knownEmpty,
                ownerDeviceID: "foreign", keyGeneration: 4),
            HydrangeaHead(
                key: writerKey, manifestID: "own", ownerGeneration: 2, snapshotSeq: 3,
                keyMissing: true, retention: knownEmpty,
                ownerDeviceID: "mirror-1", keyGeneration: 5),
            HydrangeaHead(
                key: writerKey, manifestID: "foreign", ownerGeneration: 9, snapshotSeq: 10,
                ownerDeviceID: "foreign", keyGeneration: 6),
            HydrangeaHead(
                key: writerKey, manifestID: "unknown", ownerGeneration: 11, snapshotSeq: 12)
        ]
    }

    private func makePaired(
        bridge: WriterHeadsBridge, clientCaps: WireClientCapabilities
    ) async throws -> (host: SyncHost, client: SyncClient, recorder: EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac", clientCaps: clientCaps)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, client, recorder)
    }

    /// HYDRANGEA_SHARDING §17.9 (authority half): a remote session's acquire round-trips over
    /// the real wire — an interim `queued` decision when the waiter parks, the final
    /// `granted` once the contending holder releases, and a wire release that frees the path
    /// on the authority (carrying its fence heads).
    @Test func lockAcquireQueueGrantReleaseRoundTrip() async throws {
        let store = try makeStore()
        let lm = HydrangeaLockManager()
        let localA = SessionID(rawValue: "local-A")
        let remoteB = SessionID(rawValue: "remote-B")
        let dev = LockDomain("dev")
        #expect(await lm.acquire(localA, domain: dev, files: ["x"]) == .granted)
        let (client, recorder) = try await makePaired(store: store, lockManager: lm)

        // Contended acquire from the remote session: the authority answers `queued` first.
        await client.send(.hydrangeaLockAcquire(HydrangeaLockRequest(
            requestID: "lk-1", projectUUID: projectUUID, domainRef: "dev",
            sessionID: remoteB.rawValue, paths: ["x"])))
        _ = await recorder.waitFor {
            if case .hydrangeaLockDecision(let d) = $0 {
                return d.requestID == "lk-1" && d.outcome == .queued
            }
            return false
        }
        #expect(await lm.isWaiting(remoteB))

        // The holder's work lands → the parked wire waiter is granted (never both holders).
        await lm.release(localA, paths: ["x"])
        _ = await recorder.waitFor {
            if case .hydrangeaLockDecision(let d) = $0 {
                return d.requestID == "lk-1" && d.outcome == .granted
            }
            return false
        }
        #expect(await lm.heldPaths(remoteB) == ["x"])
        #expect(await lm.heldPaths(localA).isEmpty)

        // Wire release (with the landing host's fence heads) frees the path.
        let fence = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: String(repeating: "b", count: 64), ownerGeneration: 1, snapshotSeq: 1)
        await client.send(.hydrangeaLockRelease(HydrangeaLockRequest(
            requestID: "lk-2", projectUUID: projectUUID, domainRef: "dev",
            sessionID: remoteB.rawValue, paths: nil, requiredHeads: [fence])))
        let releaseDecision = await recorder.waitFor {
            if case .hydrangeaLockDecision(let d) = $0 {
                return d.requestID == "lk-2" && d.outcome == .released
            }
            return false
        }
        guard case .hydrangeaLockDecision(let decision) = releaseDecision else { return }
        #expect(decision.outcome == .released)
        var waited = 0
        while await !lm.heldPaths(remoteB).isEmpty, waited < 2000 {
            try? await Task.sleep(for: .milliseconds(5))
            waited += 5
        }
        #expect(await lm.heldPaths(remoteB).isEmpty)
    }

    // MARK: - §2.8 writer-head proxy gate

    /// An authority that omits the bit — every host built before slice 3 — must never be handed a
    /// writer-bearing fence head: it would apply the lanes into a single-lane view and collapse
    /// two writers' heads into one. The release fails locally, before the frame is sent, so the
    /// claim survives for retry (the same fail-closed reading as an unreachable peer).
    @Test func writerBearingReleaseIsFencedByAMissingAuthorityBit() async throws {
        let locks = HydrangeaLockManager()
        let remote = SessionID(rawValue: "remote-B")
        #expect(await locks.acquire(remote, domain: LockDomain("dev"), files: ["x"]) == .granted)
        let mesh = try await makeConnectedAuthority(materializes: false, locks: locks)

        let released = await mesh.client.hydrangeaLockRelease(
            projectUUID: projectUUID, domainRef: "dev", sessionID: remote.rawValue, paths: nil,
            requiredHeads: [writerBearingFence()], from: mesh.authorityID)

        #expect(!released)
        // Nothing reached the authority, so the claim is intact and retryable.
        #expect(await locks.heldPaths(remote) == ["x"])
        await mesh.stop()
    }

    private func writerBearingFence() -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: String(repeating: "c", count: 64), ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "landing-writer", keyGeneration: 2)
    }

    /// A landing host's `PeerClient` connected to a live lock authority whose Welcome advertises
    /// `canMaterializeProjects == materializes`. Relay-only routing keeps the dial deterministic.
    private func makeConnectedAuthority(
        materializes: Bool, locks: HydrangeaLockManager
    ) async throws -> ConnectedAuthority {
        let authorityIdentity = DeviceIdentity()
        let authorityStore = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(
            identity: authorityIdentity,
            bridge: FakeSyncBridge(
                capabilities: WireCapabilities(
                    canModifyToolInput: true, allowAlwaysScopes: [],
                    canServeHydrangea: true, canMaterializeProjects: materializes),
                lockManager: locks),
            store: authorityStore,
            dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)

        let landingIdentity = DeviceIdentity()
        await authorityStore.upsert(PairedDevice(
            deviceID: landingIdentity.hostID, label: "Landing Mac",
            staticPublicKey: landingIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let landingStore = InMemoryPairedDeviceStore()
        await landingStore.upsert(PairedDevice(
            deviceID: authorityIdentity.hostID, label: "Authority Mac",
            staticPublicKey: authorityIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "authority-token"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "authority-token", to: listener)
        let client = PeerClient(
            identity: landingIdentity, store: landingStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: landingIdentity.hostID, deviceLabel: "Landing Mac",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        let connected = await poll { (await client.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == authorityIdentity.hostID)
        return ConnectedAuthority(
            client: client, authorityID: authorityIdentity.hostID, host: host)
    }

    private struct ConnectedAuthority {
        let client: PeerClient
        let authorityID: String
        let host: SyncHost

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

}

/// Canonical writer-head fixture with a live broadcast leg. The heads are deliberately not backed
/// by the legacy bare-key store view: duplicate writer lanes must reach `ConnectionHandler` intact
/// before its per-connection compatibility projection runs.
private actor WriterHeadsBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "writer-holder", hostName: "Writer Holder")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)
    let modelCatalog = WireModelCatalog.empty

    private let heads: [HydrangeaHead]
    /// Only markers the host has *proved* at reply time; the bridge is the seam that does the
    /// proving, so a test bridge that holds none is exactly a host with no live proof.
    private let appliedPins: [HydrangeaAppliedProjectPin]
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?

    init(heads: [HydrangeaHead], appliedPins: [HydrangeaAppliedProjectPin] = []) {
        self.heads = heads
        self.appliedPins = appliedPins
    }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        guard let projectUUID else { return heads }
        return heads.filter { $0.key.projectUUID == projectUUID }
    }

    func hydrangeaAppliedProjectPins(
        projectUUID: UUID?
    ) async -> [HydrangeaAppliedProjectPin] {
        guard let projectUUID else { return appliedPins }
        return appliedPins.filter { $0.sourceProjectUUID == projectUUID }
    }

    func push(_ broadcast: HostBroadcast) {
        broadcastContinuation?.yield(broadcast)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func broadcasts() -> AsyncStream<HostBroadcast> {
        AsyncStream { continuation in broadcastContinuation = continuation }
    }
}

/// A holder that serves exactly one transcript, however it came by it — a live controller, an
/// owned file on disk, or a mirror synced from another device. `serveTranscriptFetch` can't tell
/// the three apart and mustn't try: it ships what the bridge answers, verbatim.
private actor TranscriptHoldingBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "holder", hostName: "Holder Mac")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true)
    let modelCatalog = WireModelCatalog.empty

    private let held: [SessionID: (header: SessionHeader, revertEpoch: UInt64?, events: [AgentEvent])]
    /// How many times the wire actually reached the holder — the format gate must reject *before*
    /// this, so a skewed requester can't make an old holder read a transcript it can't describe.
    private(set) var fetchCalls = 0

    init(held: [SessionID: (header: SessionHeader, revertEpoch: UInt64?, events: [AgentEvent])]) {
        self.held = held
    }

    func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
        -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        fetchCalls += 1
        guard let entry = held[id] else { return nil }
        let events = afterSeq == 0 ? entry.events : entry.events.filter { $0.seq > afterSeq }
        return (afterSeq == 0 ? entry.header : nil, entry.revertEpoch, events)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func broadcasts() -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
}

/// Full-transcript mesh sync, observed from the wire (SYNC §5.9): `fetchTranscript` served
/// end-to-end through a real `SyncHost`/`SyncClient` pair over an in-memory pipe. Everything the
/// mirroring client depends on lives in `serveTranscriptFetch`'s reply shape — the header only on
/// a full fetch, 500-event batching, the terminal `throughSeq`/`revertEpoch`, and the two refusal
/// reasons — and none of it was covered end-to-end before Phase 5.
@Suite("Transcript fetch wire loopback", .serialized)
struct TranscriptFetchWireLoopbackTests {

    private func makePaired(
        bridge: TranscriptHoldingBridge
    ) async throws -> (client: SyncClient, recorder: EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (client, recorder)
    }

}

/// A runner that announces what credentials it lacks on connect (HYDRANGEA_RUNNER §6) and records
/// what it was handed. Its `hostInfo` deliberately names a *different* device than the static key
/// it authenticates with, because that is the interesting attack on the credential mesh: the hello
/// and the need are both peer-supplied, so a runner can call itself the Mac that produces
/// Hydrangea project keys. Nothing downstream may believe it.
private actor CredentialAskingBridge: SyncHostBridge {
    let hostInfo: HostInfo
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canReceiveSealedCredentials: true)
    let modelCatalog = WireModelCatalog.empty
    /// The other half of the claim: the welcome's `hostKind`. A runner asserting `.mac` here is
    /// asserting it is a *producer* of project keys, so this is the field a dialer would have to
    /// read to be fooled about the kind.
    let hostKind = PeerKind.mac

    private let need: WireCredentialNeed?
    /// Every provision that actually came back over the wire, so a test can assert on what a
    /// requester was able to *obtain* rather than only on what the responder was asked for.
    private(set) var provisions: [SealedCredentialEnvelope] = []

    init(claimedHostID: String, need: WireCredentialNeed? = nil) {
        self.hostInfo = HostInfo(hostID: claimedHostID, hostName: "Cloud Runner")
        self.need = need
    }

    func credentialNeed() async -> WireCredentialNeed? { need }

    func receiveCredentialProvision(
        _ envelope: SealedCredentialEnvelope, from deviceID: String
    ) async {
        provisions.append(envelope)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    func broadcasts() -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
}

/// What the credential handlers were actually *told*. A kind restricted to one class of peer can
/// only be judged against an identity, so the arguments a handler received — not the ciphertext it
/// returned — are the property under test here.
private actor CredentialHandlerLog {
    struct Seal: Sendable {
        let need: WireCredentialNeed
        let deviceID: String
        let kind: PeerKind
    }
    struct Landing: Sendable {
        let envelope: SealedCredentialEnvelope
        let deviceID: String
        let kind: PeerKind
    }

    private(set) var authenticatedSeals: [Seal] = []
    private(set) var identityFreeSeals: [WireCredentialNeed] = []
    private(set) var authenticatedLandings: [Landing] = []
    private(set) var identityFreeLandings: [SealedCredentialEnvelope] = []

    func recordSeal(_ need: WireCredentialNeed, _ deviceID: String, _ kind: PeerKind) {
        authenticatedSeals.append(Seal(need: need, deviceID: deviceID, kind: kind))
    }
    func recordSeal(_ need: WireCredentialNeed) { identityFreeSeals.append(need) }
    func recordLanding(
        _ envelope: SealedCredentialEnvelope, _ deviceID: String, _ kind: PeerKind
    ) {
        authenticatedLandings.append(Landing(envelope: envelope, deviceID: deviceID, kind: kind))
    }
    func recordLanding(_ envelope: SealedCredentialEnvelope) {
        identityFreeLandings.append(envelope)
    }
}

/// Where the identity behind a credential decision comes from, observed on the wire: a real
/// `SyncHost` runner asking a real `PeerClient` Mac for credentials, and pushing one back.
///
/// Hydrangea project keys are the first credential kind restricted to *one class of peer* — a
/// paired runner may receive them, a phone or a sibling Mac may not, and only an exact `.mac` may
/// produce them. Every field of `credentialNeeded` and `credentialUpdate` is peer-supplied, so the
/// restriction can only hold if the transport, not the message, names the peer. These tests pin
/// exactly that seam: which handler each arm reaches, and what it is told about the peer.
///
/// The decision itself lives in `AppStore`/`CredentialProvider` (covered in `ManagedGitSyncTests`,
/// which drives the real delegate); this file deliberately references neither, because it is
/// twinned into the standalone Hydrangea package where neither exists.
@Suite("Credential mesh wire loopback", .serialized)
struct CredentialMeshWireLoopbackTests {
    /// A kind every paired peer may hold — the control beside the restricted one.
    private static let unrestricted = CredentialKind.gitCredentialBundle
    /// The recipient-restricted kind (slice-4 §3.3): only a paired runner may be sealed to.
    private static let restricted = CredentialKind.hydrangeaProjectKeyBundle
    /// A sealing key the *requester* chose. Nothing here opens a box, so it never needs to be a
    /// real one: its only job is to be attacker-controlled and so prove the responder is handed
    /// the need verbatim and does the judging itself.
    private static let requestedKey = Data(repeating: 0xA5, count: 32)
    /// The producer this runner claims to be, in both its `hostID` and its `hostKind`.
    private static let claim = "MAC-PRODUCER-CLAIM"

    /// An opaque record. These tests exercise the authorization seam, which is decided before any
    /// plaintext exists, so no test here holds key material of any kind.
    private static func opaqueEnvelope(_ kinds: [CredentialKind]) -> SealedCredentialEnvelope {
        SealedCredentialEnvelope(records: kinds.map {
            SealedCredentialRecord(
                kind: $0, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                box: SealedCredentialBox(
                    ephemeralPublicKey: Data(repeating: 7, count: 32),
                    ciphertext: Data("opaque".utf8)))
        })
    }

    /// One runner host and the Mac `PeerClient` that dials it, pinned in both directions.
    /// `pinnedKind` is what the *Mac's own store* says the runner is; the runner's hello claims
    /// `claimedHostID` and can never change either fact. (A phone is not dialed at all —
    /// `reconcile` only dials `canOwnSessions` peers — which is why the phone case belongs with
    /// the delegate tests rather than here.)
    private func makeMesh(
        pinnedKind: PeerKind, claimedHostID: String = Self.claim,
        need: WireCredentialNeed? = nil
    ) async throws -> (
        host: SyncHost, bridge: CredentialAskingBridge, runnerDeviceID: String,
        client: PeerClient, macDeviceID: String, macStore: InMemoryPairedDeviceStore
    ) {
        let bridge = CredentialAskingBridge(claimedHostID: claimedHostID, need: need)
        let runnerIdentity = DeviceIdentity()
        let runnerStore = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: runnerIdentity, bridge: bridge, store: runnerStore)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let macIdentity = DeviceIdentity()
        // Control scope on both ends: `deliverCredentialNeed`/`deliverCredentialUpdate` require
        // `.approve`, so a lesser pin would make these tests pass for the wrong reason.
        await runnerStore.upsert(PairedDevice(
            deviceID: macIdentity.hostID, label: "Mac A",
            staticPublicKey: macIdentity.staticPublicKey, scope: .control,
            pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let macStore = InMemoryPairedDeviceStore()
        await macStore.upsert(PairedDevice(
            deviceID: runnerIdentity.hostID, label: "Cloud Runner",
            staticPublicKey: runnerIdentity.staticPublicKey, scope: .control,
            pairedAt: Date(), kind: pinnedKind, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "runner.local:41000")))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "runner.local", to: listener)
        let client = PeerClient(
            identity: macIdentity, store: macStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: macIdentity.hostID, deviceLabel: "Mac A",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        return (
            host, bridge, runnerIdentity.hostID, client, macIdentity.hostID, macStore)
    }

    /// The seal responder learns who asked from the *pin*, never from the wire. A runner whose
    /// hello names the producer Mac still arrives as itself: the device ID is the one its static
    /// key is pinned under, and the kind is the one this Mac wrote at pairing. Those two facts are
    /// the only ones that can restrict project keys to a runner, so a need able to name its own
    /// recipient — or a hello able to rename its sender — would be the whole vulnerability.
    ///
    /// The need itself still reaches the responder verbatim, requested key included: judging it is
    /// the responder's job (it compares against the key it learned from this peer's manifest), and
    /// a transport that pre-filtered would hide that decision from the tests that own it.
    @Test func credentialNeedIsAnsweredWithThePinNotTheHellosClaim() async throws {
        let log = CredentialHandlerLog()
        let mesh = try await makeMesh(
            pinnedKind: .cloud,
            need: WireCredentialNeed(
                kinds: [Self.restricted, Self.unrestricted],
                sealingPublicKey: Self.requestedKey))
        await mesh.client.setCredentialHandlers(
            manifest: { nil },
            seal: { need in
                await log.recordSeal(need)
                return nil
            },
            landUpdate: { envelope in await log.recordLanding(envelope) })
        await mesh.client.setAuthenticatedCredentialSealHandler { need, deviceID, kind in
            await log.recordSeal(need, deviceID, kind)
            // Answer with the unrestricted kind only, the way a Mac answering a peer it has *not*
            // authorized for project keys does, so the wire assertion below is meaningful.
            return Self.opaqueEnvelope([Self.unrestricted])
        }
        _ = await mesh.client.start()

        let seals = await poll { await log.authenticatedSeals }
        let seal = try #require(seals.first)
        #expect(seal.deviceID == mesh.runnerDeviceID)
        #expect(seal.deviceID != Self.claim)
        // The hello said `.mac`; the pin said `.cloud`. The responder was told `.cloud`.
        #expect(seal.kind == .cloud)
        #expect(seal.need.kinds == [Self.restricted, Self.unrestricted])
        #expect(seal.need.sealingPublicKey == Self.requestedKey)
        // The authenticated responder is *preferred*, not merely available: the identity-free one
        // must not also run, or a kind it refused would get a second, blinder chance.
        let identityFree = await log.identityFreeSeals
        #expect(identityFree.isEmpty)

        // And the answer really completed the round trip, so this is the live arm.
        let provisions = await poll { await mesh.bridge.provisions }
        #expect(provisions.flatMap(\.records).map(\.kind) == [Self.unrestricted])

        await mesh.client.stop()
        await mesh.host.stop()
    }

    /// With no authenticated responder installed, the arm falls back to the identity-free one —
    /// which is told the need and nothing else. It cannot know whether the asker is a runner, a
    /// sibling Mac, or a peer unpaired a second ago, so it can only answer kinds whose audience is
    /// every paired peer; the restricted kind must not cross the wire from this arm at all.
    @Test func credentialNeedWithoutAnAuthenticatedResponderSealsNoRestrictedKind() async throws {
        let log = CredentialHandlerLog()
        let mesh = try await makeMesh(
            pinnedKind: .cloud,
            need: WireCredentialNeed(
                kinds: [Self.restricted, Self.unrestricted],
                sealingPublicKey: Self.requestedKey))
        await mesh.client.setCredentialHandlers(
            manifest: { nil },
            seal: { need in
                await log.recordSeal(need)
                return Self.opaqueEnvelope(need.kinds.filter { $0 != Self.restricted })
            },
            landUpdate: { envelope in await log.recordLanding(envelope) })
        _ = await mesh.client.start()

        let needs = await poll { await log.identityFreeSeals }
        #expect(needs.first?.kinds == [Self.restricted, Self.unrestricted])
        let authenticated = await log.authenticatedSeals
        #expect(authenticated.isEmpty)
        let provisions = await poll { await mesh.bridge.provisions }
        let delivered = provisions.flatMap(\.records).map(\.kind)
        #expect(delivered == [Self.unrestricted])
        #expect(!delivered.contains(Self.restricted))

        await mesh.client.stop()
        await mesh.host.stop()
    }

    /// The landing half, same seam: a pushed `credentialUpdate` names no producer, so the producer
    /// is whoever the channel's pin says it is. A runner pushing a project-key bundle while its
    /// hello claims to be the producer Mac lands as a `.cloud` peer — which is what lets the
    /// delegate refuse it, since only an exact `.mac` produces project keys.
    @Test func credentialUpdateLandsUnderThePinNotTheHellosClaim() async throws {
        let log = CredentialHandlerLog()
        let mesh = try await makeMesh(pinnedKind: .cloud)
        await mesh.client.setCredentialHandlers(
            manifest: { nil }, seal: { _ in nil },
            landUpdate: { envelope in await log.recordLanding(envelope) })
        await mesh.client.setAuthenticatedCredentialUpdateHandler { envelope, deviceID, kind in
            await log.recordLanding(envelope, deviceID, kind)
        }
        _ = await mesh.client.start()
        _ = await poll { (await mesh.client.presences()).filter(\.connected) }

        await mesh.host.pushCredentialUpdate(
            to: mesh.macDeviceID, Self.opaqueEnvelope([Self.restricted]))

        let landings = await poll { await log.authenticatedLandings }
        let landing = try #require(landings.first)
        #expect(landing.deviceID == mesh.runnerDeviceID)
        #expect(landing.deviceID != Self.claim)
        #expect(landing.kind == .cloud)
        #expect(landing.envelope.records.map(\.kind) == [Self.restricted])
        let identityFree = await log.identityFreeLandings
        #expect(identityFree.isEmpty)

        await mesh.client.stop()
        await mesh.host.stop()
    }

}
