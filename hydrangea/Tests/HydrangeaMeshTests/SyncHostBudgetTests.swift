import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// The host's outbound byte budget (256 MiB per peer, 1 GiB per process by default; injected and
/// small here). Every connection charges the allowance of the device it authenticated as; control
/// sends that would pass a limit shed the offending connection only; transcript batches reserve
/// their bytes before they are encoded and wait their turn when the allowance is spent.
@Suite struct SyncHostBudgetTests {
    private static let mebibyte = 1024 * 1024

    /// The server end of a `MemoryChannel` pair that keeps a write queue like a real transport:
    /// every frame is delivered at once, but its bytes stay charged (to the bound account) until
    /// `settleWrites()` while `holdsWrites` is set — a peer that drains slower than the host writes.
    private final class AccountedChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let backlog = OutboundBacklog()
        private let lock = NSLock()
        private var holds = false
        private var held: [Int] = []
        private var closed = false

        init(_ inner: MemoryChannel) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { backlog.bytes }
        var isClosed: Bool { lock.withLock { closed } }
        func holdsWrites(_ value: Bool) { lock.withLock { holds = value } }

        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            let framed = frame.count + 4
            backlog.enqueued(framed)
            inner.send(frame)
            let held = lock.withLock { () -> Bool in
                if holds { self.held.append(framed) }
                return holds
            }
            if !held { backlog.written(framed) }
        }
        func close() {
            lock.withLock { closed = true }
            backlog.close()
            inner.close()
        }

        /// The transport finishes writing everything held back.
        func settleWrites() {
            let settled = lock.withLock { () -> [Int] in
                defer { held.removeAll() }
                return held
            }
            for bytes in settled { backlog.written(bytes) }
        }
    }

    private struct Peer {
        let client: SyncClient
        let channel: AccountedChannel
        let handler: ConnectionHandler
        let recorder: EventRecorder
    }

    private func makeHost(
        bridge: any SyncHostBridge, identity: DeviceIdentity, store: any PairedDeviceStore,
        budget: OutboundByteBudget
    ) async throws -> SyncHost {
        let host = SyncHost(
            identity: identity, bridge: bridge, store: store,
            dedupGrace: .seconds(120), budget: budget)
        // Started on a listener that accepts nothing: this subscribes the host to the bridge's
        // broadcasts, which the hand-built handlers below receive through `register`.
        try await host.start(listener: ManualListener())
        return host
    }

    /// Pairs a device on a fresh connection. The handler is built by hand (against the host, so it
    /// registers and receives broadcasts) so the test can read the line it logs when it sheds.
    private func connect(
        host: SyncHost, bridge: any SyncHostBridge, identity: DeviceIdentity,
        store: any PairedDeviceStore, budget: OutboundByteBudget, deviceID: String,
        clientIdentity: DeviceIdentity = DeviceIdentity()
    ) async -> Peer {
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let channel = AccountedChannel(serverCh)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            budget: budget)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: clientIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: deviceID,
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return Peer(client: client, channel: channel, handler: handler, recorder: recorder)
    }

    private func summary(_ id: String, titleBytes: Int = 8) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running,
            title: String(repeating: "t", count: titleBytes), branch: "nucleic/\(id)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private static func isUpdate(_ id: String) -> @Sendable (SyncClient.Event) -> Bool {
        { event in
            if case .sessionUpdated(let value) = event { return value.sessionID.rawValue == id }
            return false
        }
    }

    // MARK: - Control admission

    @Test func controlOvershootShedsOnlyTheOffendingConnection() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let slow = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "slow")
        let fast = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "fast")

        // `slow` writes nothing from here on; `fast` keeps up. Each push is ~200 KiB.
        slow.channel.holdsWrites(true)
        for index in 0..<8 {
            await bridge.push(.sessionUpdated(summary("u\(index)", titleBytes: 200 * 1024)))
        }
        let shed = await poll { slow.channel.isClosed ? [true] : [] }
        #expect(shed.first == true)
        let line = try #require(await slow.handler.lastShedLine)
        #expect(line.contains("peer budget 1 MiB"))
        #expect(line.contains("sessionUpdated="))

        // Only the offender went: the other device still receives, in order, and stays registered.
        #expect(!fast.channel.isClosed)
        await bridge.push(.sessionUpdated(summary("marker")))
        _ = await fast.recorder.waitFor(Self.isUpdate("marker"))
        #expect(await host.connectedDeviceIDs() == ["fast"])
        #expect(await fast.handler.lastShedLine == nil)

        // The shed connection's bytes went back; the fast one never held any.
        let drained = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(drained.first == true)
        #expect(budget.snapshot().processPeakCharged <= budget.peerLimit + 220 * 1024)

        await slow.client.disconnect()
        await fast.client.disconnect()
        await host.stop()
    }

    // MARK: - One account per device

    // MARK: - Transcript batches

    /// 1,200 events of ~3 KiB each: batches of 500, 500, 200 (about 1.5 MiB, 1.5 MiB, 0.6 MiB).
    private static let transcriptSession = SessionID(rawValue: "budgeted-transcript")

    private func transcriptBudget() -> OutboundByteBudget {
        // Bulk limit per peer is 12 - 4 = 8 MiB, so a transcript batch's estimate is 8 MiB: while
        // an earlier batch is still queued, the next one cannot be admitted.
        OutboundByteBudget(
            processLimit: 24 * Self.mebibyte, peerLimit: 12 * Self.mebibyte,
            processHeadroom: 8 * Self.mebibyte, peerHeadroom: 4 * Self.mebibyte)
    }

    private static func isTranscriptReply(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .transcriptChunk, .transcriptFetchComplete: return true
        default: return false
        }
    }

    @Test func theAccountReturnsToZeroAfterCloseEvenWithAStreamWaitingOnIt() async throws {
        let budget = transcriptBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let events = (1...1200).map { TranscriptBridge.event(Self.transcriptSession, UInt64($0)) }
        let bridge = TranscriptBridge(transcripts: [Self.transcriptSession: events])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let peer = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas")

        peer.channel.holdsWrites(true)
        await peer.client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-1", sessionID: Self.transcriptSession, afterSeq: 0)))
        _ = await peer.recorder.waitFor(Self.isTranscriptReply)  // batch 0, queued and unwritten
        let waiting = await poll { budget.snapshot().waiters == 1 ? [true] : [] }
        #expect(waiting.first == true)
        #expect(budget.snapshot().processCharged > 0)

        // The connection goes with the stream parked on the budget and bytes still queued.
        await peer.handler.close()
        let drained = await poll {
            let snapshot = budget.snapshot()
            return snapshot.processCharged == 0 && snapshot.waiters == 0 ? [true] : []
        }
        #expect(drained.first == true)
        #expect(budget.snapshot().processReserved == 0)
        #expect(peer.channel.isClosed)

        await peer.client.disconnect()
        await host.stop()
    }

}

// MARK: - A pause that makes no progress (atlas, 2026-10-28)

/// A connection whose bulk streams stay paused below the 128 MiB limit while its transport writes
/// nothing is closed after the no-progress deadline (an injected clock here), and every close,
/// however many times it is asked for, gives the device's bytes back once.
extension SyncHostBudgetTests {

}

/// Serves transcripts for `fetchTranscript` and nothing else.
private actor TranscriptBridge: SyncHostBridge {
    static func event(_ sessionID: SessionID, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: String(repeating: "x", count: 3 * 1024),
                isPartial: false)))
    }

    let hostInfo = HostInfo(hostID: "budget-host", hostName: "Budget Mac")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true)
    let modelCatalog = WireModelCatalog.empty

    private let transcripts: [SessionID: [AgentEvent]]

    init(transcripts: [SessionID: [AgentEvent]]) { self.transcripts = transcripts }

    func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
        -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
        guard let events = transcripts[id] else { return nil }
        return (nil, 1, events.filter { $0.seq > afterSeq })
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

// MARK: - A transcript batch over the frame cap (Canary 1025 review)

/// A transcript batch whose frame would be over `WireFraming.maxFrameSize` is never dropped while
/// the stream moves on: the requester applies batches in arrival order and ignores `batchIndex`,
/// so a skipped batch followed by `transcriptFetchComplete` would commit a gap. The batch is
/// halved until each piece fits; one event over the cap ends the stream `transcriptUnavailable`.
extension SyncHostBudgetTests {
    private static let overCapSession = SessionID(rawValue: "over-cap-transcript")

    private static func event(_ seq: UInt64, textBytes: Int) -> AgentEvent {
        AgentEvent(
            sessionID: overCapSession, seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: String(repeating: "x", count: textBytes),
                isPartial: false)))
    }

    /// Every transcript reply, in order, up to and including the terminal one.
    private func transcriptReplies(_ peer: Peer) async -> [SyncClient.Event] {
        var replies: [SyncClient.Event] = []
        while true {
            let reply = await peer.recorder.waitFor { event in
                switch event {
                case .transcriptChunk, .transcriptFetchComplete, .transcriptUnavailable: true
                default: false
                }
            }
            replies.append(reply)
            switch reply {
            case .transcriptFetchComplete, .transcriptUnavailable: return replies
            default: continue
            }
        }
    }

    @Test func anOverCapTranscriptBatchIsBisectedNeverSkipped() async throws {
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        // Four events of 5 MiB: one 500-event batch would be a 20 MiB frame.
        let events = (1...4).map { Self.event(UInt64($0), textBytes: 5 * Self.mebibyte) }
        let bridge = TranscriptBridge(transcripts: [Self.overCapSession: events])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let peer = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas")

        await peer.client.send(.fetchTranscript(TranscriptFetch(
            requestID: "big", sessionID: Self.overCapSession, afterSeq: 0)))
        let replies = await transcriptReplies(peer)

        var seqs: [[UInt64]] = []
        for reply in replies {
            switch reply {
            case .transcriptChunk(let chunk): seqs.append(chunk.events.map(\.seq))
            case .transcriptFetchComplete(let complete): #expect(complete.throughSeq == 4)
            default: Issue.record("unexpected \(reply)")
            }
        }
        #expect(seqs == [[1, 2], [3, 4]])
        if case .transcriptFetchComplete = replies.last {} else { Issue.record("no complete") }
        #expect(await host.connectedDeviceIDs() == ["atlas"])

        await peer.client.disconnect()
        await host.stop()
    }

}

// MARK: - A bounded transcript fetch (build 1026 footprint)

/// A transcript is served from a cursor over its file, one batch decoded at a time, with at most
/// two encoded batches in flight: batch n+1 is sealed only once the transport holds no more than
/// batch n. Measured here over a channel that writes one frame at a time, the way a slow link
/// drains, on a 50,000-event transcript.
extension SyncHostBudgetTests {

}

// MARK: - The transcript drain bound is per stream

/// A stream waits for its own previous batch to be written (its position in the connection's
/// queue), never for the whole connection's backlog: steady lane traffic or an earlier stream's
/// frames behind it do not hold it, and a link that writes nothing holds it only for the cap.
extension SyncHostBudgetTests {

}

// MARK: - The drain gate stays armed when the link drains during the encode

extension SyncHostBudgetTests {

}
