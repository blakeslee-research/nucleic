import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh
@testable import HydrangeaCore

/// HYDRANGEA_SHARDING §15 phase 3 (wire half): the Hydrangea verbs served end-to-end through a real
/// `SyncHost`/`SyncClient` pair over an in-memory pipe — heads, per-id manifest replies, and
/// the §8.3 shard ack window (the server must never exceed 4 un-acked data frames).
@Suite("Hydrangea wire loopback", .serialized)
struct HydrangeaWireLoopbackTests {
    private let projectUUID = UUID(uuidString: "AB12CD34-EF56-4781-9ABC-DEF123456789")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    private func makeStore() throws -> HydrangeaShardStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
    }

    /// Pair a Hydrangea-serving host with a raw client (manual verbs — so ack behavior is ours
    /// to control in the window test).
    private func makePaired(
        store: HydrangeaShardStore, lockManager: HydrangeaLockManager? = nil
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
            deviceLabel: "Mirror Mac")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (client, recorder)
    }

    @discardableResult
    private func seedManifest(
        _ store: HydrangeaShardStore, seq: UInt64, payloads: [String]
    ) async throws -> (id: String, manifest: HydrangeaManifest, shardIDs: [String]) {
        var refs: [HydrangeaManifest.ShardRef] = []
        for payload in payloads {
            let sealed = try crypto.seal(Data(payload.utf8))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
        }
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: seq,
            payloadKind: .gitPack, shards: refs, createdAtMs: seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        try await store.advanceHead(manifest.head(manifestID: sealed.id))
        return (sealed.id, manifest, refs.map(\.id))
    }

    @Test func headsFetchRoundTrip() async throws {
        let store = try makeStore()
        let seeded = try await seedManifest(store, seq: 1, payloads: ["pack-1"])
        let (client, recorder) = try await makePaired(store: store)

        await client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "req-h", projectUUID: projectUUID)))
        let event = await recorder.waitFor {
            if case .hydrangeaHeads(let reply) = $0 { return reply.requestID == "req-h" }
            return false
        }
        guard case .hydrangeaHeads(let reply) = event else { return }
        #expect(reply.heads == [seeded.manifest.head(manifestID: seeded.id)])
    }

    @Test func manifestFetchAnswersPerID() async throws {
        let store = try makeStore()
        let seeded = try await seedManifest(store, seq: 1, payloads: ["pack-1"])
        let (client, recorder) = try await makePaired(store: store)
        let absent = String(repeating: "0", count: 64)

        await client.send(.fetchHydrangeaManifests(HydrangeaBlobsFetch(
            requestID: "req-m", projectUUID: projectUUID, ids: [seeded.id, absent])))
        let dataEvent = await recorder.waitFor {
            if case .hydrangeaManifestData(let d) = $0 { return d.id == seeded.id }
            return false
        }
        guard case .hydrangeaManifestData(let served) = dataEvent else { return }
        // The served blob is the verified ciphertext — decodes to the seeded manifest.
        #expect(try HydrangeaManifest.open(served.blob, with: crypto) == seeded.manifest)
        let miss = await recorder.waitFor {
            if case .hydrangeaManifestUnavailable(let un) = $0 { return un.id == absent }
            return false
        }
        guard case .hydrangeaManifestUnavailable(let unavailable) = miss else { return }
        #expect(unavailable.reason == .notHeld)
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

    @Test func newerReleaseFormatIsCorrelatedAndRefused() async throws {
        let store = try makeStore()
        let (client, recorder) = try await makePaired(
            store: store, lockManager: HydrangeaLockManager())
        await client.send(.hydrangeaLockRelease(HydrangeaLockRequest(
            requestID: "lk-newer", projectUUID: projectUUID, domainRef: "dev",
            sessionID: "remote", paths: nil,
            formatVersion: HydrangeaFormat.version + 1)))
        let event = await recorder.waitFor {
            if case .hydrangeaLockDecision(let d) = $0 {
                return d.requestID == "lk-newer"
            }
            return false
        }
        guard case .hydrangeaLockDecision(let decision) = event else { return }
        #expect(decision.outcome == .refused)
    }

    /// The §8.3 discipline, observed from the wire: 10 shards requested, the server parks
    /// after 4 un-acked frames, acks release exactly as many more, and every shard arrives.
    @Test func shardServingHonorsTheAckWindow() async throws {
        let store = try makeStore()
        let seeded = try await seedManifest(
            store, seq: 1, payloads: (1...10).map { "shard-payload-\($0)" })
        let (client, recorder) = try await makePaired(store: store)

        await client.send(.fetchHydrangeaShards(HydrangeaBlobsFetch(
            requestID: "req-s", projectUUID: projectUUID, ids: seeded.shardIDs)))

        // Exactly the window arrives, then the server parks (no acks sent yet).
        var received: [String] = []
        for _ in 0..<HydrangeaFormat.shardAckWindow {
            let event = await recorder.waitFor {
                if case .hydrangeaShardData = $0 { return true }
                return false
            }
            if case .hydrangeaShardData(let d) = event { received.append(d.id) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await !recorder.hasBuffered {
            if case .hydrangeaShardData = $0 { return true }
            return false
        })

        // Ack two ⇒ exactly two more; ack everything ⇒ the rest.
        await client.send(.hydrangeaShardAck(
            HydrangeaShardAck(requestID: "req-s", ids: Array(received.prefix(2)))))
        for _ in 0..<2 {
            let event = await recorder.waitFor {
                if case .hydrangeaShardData = $0 { return true }
                return false
            }
            if case .hydrangeaShardData(let d) = event { received.append(d.id) }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await !recorder.hasBuffered {
            if case .hydrangeaShardData = $0 { return true }
            return false
        })

        await client.send(.hydrangeaShardAck(HydrangeaShardAck(requestID: "req-s", ids: received)))
        while received.count < seeded.shardIDs.count {
            let event = await recorder.waitFor {
                if case .hydrangeaShardData = $0 { return true }
                return false
            }
            if case .hydrangeaShardData(let d) = event { received.append(d.id) }
        }
        #expect(Set(received) == Set(seeded.shardIDs))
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
    private func transcriptEvent(_ sessionID: SessionID, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: "line \(seq)", isPartial: false)))
    }

    private func transcriptHeader(_ sessionID: SessionID, epoch: UInt64?) -> SessionHeader {
        SessionHeader(
            sessionID: sessionID, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000), revertEpoch: epoch)
    }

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

    /// Drain one fetch: every chunk in arrival order, then the terminal completion.
    private func drainFetch(
        _ recorder: EventRecorder, requestID: String
    ) async -> (chunks: [TranscriptChunk], complete: TranscriptFetchComplete?) {
        var chunks: [TranscriptChunk] = []
        while true {
            let event = await recorder.waitFor {
                switch $0 {
                case .transcriptChunk(let c): return c.requestID == requestID
                case .transcriptFetchComplete(let c): return c.requestID == requestID
                default: return false
                }
            }
            switch event {
            case .transcriptChunk(let chunk): chunks.append(chunk)
            case .transcriptFetchComplete(let complete): return (chunks, complete)
            default: return (chunks, nil)
            }
        }
    }

    /// The full fetch a cold mirror makes: every event in one batch, plus the header it needs to
    /// write a faithful line 0, plus the holder's epoch to verify the serve against.
    @Test func fetchTranscriptRoundTripsHeaderAndEvents() async throws {
        let sessionID = SessionID(rawValue: "wire-full")
        let header = transcriptHeader(sessionID, epoch: 3)
        let events = (1...3).map { transcriptEvent(sessionID, UInt64($0)) }
        let bridge = TranscriptHoldingBridge(held: [sessionID: (header, 3, events)])
        let (client, recorder) = try await makePaired(bridge: bridge)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-full", sessionID: sessionID, afterSeq: 0)))
        let (chunks, complete) = await drainFetch(recorder, requestID: "tx-full")

        #expect(chunks.map(\.batchIndex) == [0])
        #expect(chunks.flatMap(\.events) == events)
        let done = try #require(complete)
        #expect(done.sessionID == sessionID)
        #expect(done.throughSeq == 3)
        #expect(done.revertEpoch == 3)
        let shipped = try #require(done.headerJSON)
        #expect(try SessionHeader.decodeFromWire(shipped) == header)
    }

    /// A warm mirror tops up from its highest contiguous seq. The gap only, and no header: the
    /// requester already wrote line 0 on the full fetch, so re-shipping it would be waste the
    /// batching discipline is specifically trying to avoid.
    @Test func fetchTranscriptOmitsHeaderOnIncrementalFetch() async throws {
        let sessionID = SessionID(rawValue: "wire-topup")
        let events = (1...5).map { transcriptEvent(sessionID, UInt64($0)) }
        let bridge = TranscriptHoldingBridge(
            held: [sessionID: (transcriptHeader(sessionID, epoch: 3), 3, events)])
        let (client, recorder) = try await makePaired(bridge: bridge)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-topup", sessionID: sessionID, afterSeq: 3)))
        let (chunks, complete) = await drainFetch(recorder, requestID: "tx-topup")

        #expect(chunks.flatMap(\.events).map(\.seq) == [4, 5])
        let done = try #require(complete)
        #expect(done.headerJSON == nil)
        #expect(done.throughSeq == 5)
        // The epoch rides top-ups too — that's what lets the requester reject a serve that raced
        // a revert instead of stitching it onto the mirror at reused seqs.
        #expect(done.revertEpoch == 3)

        // Already current: no batches at all, and `throughSeq` falls back to the request's cursor
        // so the requester learns there is no gap rather than inferring one from silence.
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-current", sessionID: sessionID, afterSeq: 5)))
        let (empty, currentComplete) = await drainFetch(recorder, requestID: "tx-current")
        #expect(empty.isEmpty)
        #expect(try #require(currentComplete).throughSeq == 5)
    }

    /// The batching bound, from the wire: 1,200 events arrive as 500 / 500 / 200 in ascending
    /// batch order with no seq lost, duplicated or reordered across the frame boundaries.
    @Test func fetchTranscriptChunksAtFiveHundredEvents() async throws {
        let sessionID = SessionID(rawValue: "wire-batches")
        let events = (1...1200).map { transcriptEvent(sessionID, UInt64($0)) }
        let bridge = TranscriptHoldingBridge(
            held: [sessionID: (transcriptHeader(sessionID, epoch: nil), nil, events)])
        let (client, recorder) = try await makePaired(bridge: bridge)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-batch", sessionID: sessionID, afterSeq: 0)))
        let (chunks, complete) = await drainFetch(recorder, requestID: "tx-batch")

        #expect(chunks.map(\.batchIndex) == [0, 1, 2])
        #expect(chunks.map(\.events.count) == [
            TranscriptChunk.maxEventsPerBatch, TranscriptChunk.maxEventsPerBatch, 200,
        ])
        #expect(chunks.flatMap(\.events).map(\.seq) == (1...1200).map(UInt64.init))
        let done = try #require(complete)
        #expect(done.throughSeq == 1200)
        // A pre-epoch holder answers nil rather than 0 — the requester then can't verify and
        // treats the copy as best-effort, which is a different decision from "epoch 0".
        #expect(done.revertEpoch == nil)
    }

    /// The expected answer while probing peers for one that holds the session: a clean refusal,
    /// not an empty success a requester could mistake for "held, but empty".
    @Test func fetchTranscriptRepliesNotHeldForUnknownSession() async throws {
        let bridge = TranscriptHoldingBridge(held: [:])
        let (client, recorder) = try await makePaired(bridge: bridge)
        let sessionID = SessionID(rawValue: "wire-absent")

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-miss", sessionID: sessionID, afterSeq: 0)))
        let event = await recorder.waitFor {
            if case .transcriptUnavailable(let u) = $0 { return u.requestID == "tx-miss" }
            return false
        }
        guard case .transcriptUnavailable(let unavailable) = event else { return }
        #expect(unavailable.sessionID == sessionID)
        #expect(unavailable.reason == .notHeld)
        #expect(await !recorder.hasBuffered {
            if case .transcriptChunk = $0 { return true }
            return false
        })
    }

    /// The format gate, ahead of everything else: a requester from a newer build is refused before
    /// the holder is even asked, so no half-understood transcript is shipped in a shape the
    /// requester asked us not to use.
    @Test func fetchTranscriptRepliesUnsupportedFormatOnVersionSkew() async throws {
        let sessionID = SessionID(rawValue: "wire-skew")
        let events = (1...2).map { transcriptEvent(sessionID, UInt64($0)) }
        let bridge = TranscriptHoldingBridge(
            held: [sessionID: (transcriptHeader(sessionID, epoch: 1), 1, events)])
        let (client, recorder) = try await makePaired(bridge: bridge)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-skew", sessionID: sessionID, afterSeq: 0,
            formatVersion: TranscriptSyncFormat.version + 1)))
        let event = await recorder.waitFor {
            if case .transcriptUnavailable(let u) = $0 { return u.requestID == "tx-skew" }
            return false
        }
        guard case .transcriptUnavailable(let unavailable) = event else { return }
        #expect(unavailable.reason == .unsupportedFormat)
        #expect(await bridge.fetchCalls == 0)

        // The same session at the supported version still serves — the gate is per-request.
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-ok", sessionID: sessionID, afterSeq: 0)))
        let (chunks, complete) = await drainFetch(recorder, requestID: "tx-ok")
        #expect(chunks.flatMap(\.events).map(\.seq) == [1, 2])
        #expect(try #require(complete).throughSeq == 2)
        #expect(await bridge.fetchCalls == 1)
    }

    /// A mirror-holding peer re-serving what it synced from someone else. The epoch it ships is
    /// the *mirror header's own* — the generation the copy was taken at — on the completion and
    /// in the shipped header alike. Re-stamping either with a local counter would let a requester
    /// verify a stale copy against the wrong generation and stitch it on at reused seqs.
    @Test func mirrorBackedServeCarriesItsOwnHeaderEpoch() async throws {
        let sessionID = SessionID(rawValue: "wire-mirror")
        let mirrorHeader = transcriptHeader(sessionID, epoch: 7)
        let events = (1...4).map { transcriptEvent(sessionID, UInt64($0)) }
        let bridge = TranscriptHoldingBridge(held: [sessionID: (mirrorHeader, 7, events)])
        let (client, recorder) = try await makePaired(bridge: bridge)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-mirror", sessionID: sessionID, afterSeq: 0)))
        let (chunks, complete) = await drainFetch(recorder, requestID: "tx-mirror")

        #expect(chunks.flatMap(\.events).map(\.seq) == [1, 2, 3, 4])
        let done = try #require(complete)
        #expect(done.revertEpoch == 7)
        let shipped = try SessionHeader.decodeFromWire(try #require(done.headerJSON))
        #expect(shipped.revertEpoch == 7)
        #expect(shipped == mirrorHeader)

        // A top-up off the same mirror keeps the copy's epoch and still omits the header.
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-mirror-topup", sessionID: sessionID, afterSeq: 2)))
        let (topup, topupComplete) = await drainFetch(recorder, requestID: "tx-mirror-topup")
        #expect(topup.flatMap(\.events).map(\.seq) == [3, 4])
        let topupDone = try #require(topupComplete)
        #expect(topupDone.headerJSON == nil)
        #expect(topupDone.revertEpoch == 7)
    }
}
