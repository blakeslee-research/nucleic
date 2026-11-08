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

    @Test func aControlSendPastTheProcessBudgetShedsWithThatReason() async throws {
        let budget = OutboundByteBudget(
            processLimit: Self.mebibyte, peerLimit: 64 * Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let peer = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas")

        peer.channel.holdsWrites(true)
        for index in 0..<8 {
            await bridge.push(.sessionUpdated(summary("u\(index)", titleBytes: 200 * 1024)))
        }
        let shed = await poll { peer.channel.isClosed ? [true] : [] }
        #expect(shed.first == true)
        let line = try #require(await peer.handler.lastShedLine)
        #expect(line.contains("process budget 1 MiB"))
        #expect(!line.contains("peer budget"))

        await peer.client.disconnect()
        await host.stop()
    }

    // MARK: - One account per device

    @Test func twoConnectionsFromOneDeviceShareOneAccount() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: 32 * Self.mebibyte)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        // The same device (same pinned key) connects twice, e.g. a redial overlapping its old link.
        let deviceKey = DeviceIdentity()
        let first = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "shared", clientIdentity: deviceKey)
        let second = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "shared", clientIdentity: deviceKey)
        first.channel.holdsWrites(true)
        second.channel.holdsWrites(true)

        await bridge.push(.sessionUpdated(summary("a", titleBytes: 64 * 1024)))
        await bridge.push(.sessionUpdated(summary("b", titleBytes: 64 * 1024)))
        _ = await first.recorder.waitFor(Self.isUpdate("b"))
        _ = await second.recorder.waitFor(Self.isUpdate("b"))

        // One entry for the device, charged for both connections' queues together.
        let snapshot = budget.snapshot()
        #expect(snapshot.peers.filter { $0.peer == "shared" }.count == 1)
        let shared = try #require(snapshot.peer("shared"))
        let heldByFirst = try #require(first.channel.outboundBacklogBytes)
        let heldBySecond = try #require(second.channel.outboundBacklogBytes)
        #expect(heldByFirst > 128 * 1024)
        #expect(heldBySecond > 128 * 1024)
        #expect(shared.inFlight == heldByFirst + heldBySecond)
        #expect(snapshot.processCharged == shared.charged)
        #expect(snapshot.peers.contains { $0.peer == nil } == false)  // nothing left anonymous

        // Closing one connection returns its share and leaves the other's.
        await first.handler.close()
        let remaining = await poll {
            budget.snapshot().peer("shared")?.charged == heldBySecond ? [true] : []
        }
        #expect(remaining.first == true)

        await first.client.disconnect()
        await second.client.disconnect()
        await host.stop()
    }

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

    @Test func transcriptBatchesWaitForTheBudgetAndArriveInOrder() async throws {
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

        // The first batch goes out; the queue it left behind leaves no room for the next.
        let first = await peer.recorder.waitFor(Self.isTranscriptReply)
        guard case .transcriptChunk(let chunk) = first, chunk.batchIndex == 0 else {
            Issue.record("expected batch 0, got \(first)"); return
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await peer.recorder.hasBuffered(Self.isTranscriptReply) == false)
        #expect(budget.snapshot().peer("atlas")?.reserved == 0)

        // The transport drains: the rest follows in batchIndex order, then the terminal frame.
        var replies = ["0"]
        while replies.last != "done" {
            peer.channel.settleWrites()
            let reply = await peer.recorder.waitFor(Self.isTranscriptReply)
            switch reply {
            case .transcriptChunk(let chunk): replies.append("\(chunk.batchIndex)")
            case .transcriptFetchComplete(let complete):
                #expect(complete.throughSeq == 1200)
                replies.append("done")
            default: break
            }
        }
        #expect(replies == ["0", "1", "2", "done"])

        // Never over a limit, even at the hand-off where a batch is reserved and queued at once.
        let snapshot = budget.snapshot()
        #expect(snapshot.processPeakCharged <= budget.processLimit)
        #expect((snapshot.peer("atlas")?.peakCharged ?? .max) <= budget.peerLimit)
        #expect(snapshot.waiters == 0)
        #expect(await host.connectedDeviceIDs() == ["atlas"])

        await peer.client.disconnect()
        await host.stop()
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

    @Test func aPlainSessionLeavesTheAccountAtZeroOnceWritten() async throws {
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let peer = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas")

        await peer.client.send(.listSessions)
        _ = await peer.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        #expect(budget.snapshot().peer("atlas")?.charged == 0)
        #expect(budget.snapshot().processPeakCharged > 0)  // the welcome and the list were charged

        await peer.client.disconnect()
        await host.stop()
        let closed = await poll { peer.channel.isClosed ? [true] : [] }
        #expect(closed.first == true)
        #expect(budget.snapshot().processCharged == 0)
    }
}

// MARK: - A pause that makes no progress (atlas, 2026-10-28)

/// A connection whose bulk streams stay paused below the 128 MiB limit while its transport writes
/// nothing is closed after the no-progress deadline (an injected clock here), and every close,
/// however many times it is asked for, gives the device's bytes back once.
extension SyncHostBudgetTests {
    /// The backpressure clock a test moves by hand.
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private let start = ContinuousClock.now
        private var offset: Duration = .zero
        func now() -> ContinuousClock.Instant { lock.withLock { start.advanced(by: offset) } }
        func advance(by duration: Duration) { lock.withLock { offset += duration } }
    }

    private actor EndedDevices {
        private(set) var ended: [String] = []
        func note(_ deviceID: String) { ended.append(deviceID) }
    }

    /// `connect`, with a 64 KiB high-water mark and the injected clock.
    private func connectPausable(
        host: SyncHost, bridge: any SyncHostBridge, identity: DeviceIdentity,
        store: any PairedDeviceStore, budget: OutboundByteBudget, deviceID: String,
        clock: ManualClock, clientIdentity: DeviceIdentity = DeviceIdentity()
    ) async -> Peer {
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let channel = AccountedChannel(serverCh)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            bulkHighWater: 64 * 1024, budget: budget,
            bulkNoProgressDeadline: .seconds(120), now: { clock.now() })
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

    @Test func aPauseThatWritesNothingClosesAfterTheNoProgressDeadline() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: 32 * Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let ended = EndedDevices()
        await host.setPeerConnectionsEndedHandler { await ended.note($0) }
        let clock = ManualClock()
        let peer = await connectPausable(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas", clock: clock)

        // The peer stops reading: 200 KiB queue past the 64 KiB mark and bulk streams pause, far
        // below the 128 MiB limit the stall rule watches.
        peer.channel.holdsWrites(true)
        await bridge.push(.sessionUpdated(summary("u0", titleBytes: 200 * 1024)))
        _ = await peer.recorder.waitFor(Self.isUpdate("u0"))
        let paused = await poll { await peer.handler.backlogDiagnostics().bulkPaused ? [true] : [] }
        #expect(paused.first == true)
        let lane = Task { await peer.handler.waitForOutboundCapacity() }
        #expect((budget.snapshot().peer("atlas")?.charged ?? 0) > 200 * 1024)

        // Short of the deadline the connection stays, its oldest byte aging.
        clock.advance(by: .seconds(119))
        try await Task.sleep(for: .milliseconds(400))
        #expect(!peer.channel.isClosed)
        let aging = await peer.handler.backlogDiagnostics()
        #expect((aging.oldestQueuedAgeMs ?? 0) >= 119_000)
        #expect(aging.device == "atlas")

        // Past it the next watch tick closes it: one line, the pause's waiter let go, every byte
        // back and the device gone from the host.
        clock.advance(by: .seconds(2))
        let shed = await poll { peer.channel.isClosed ? [true] : [] }
        #expect(shed.first == true)
        let line = try #require(await peer.handler.lastShedLine)
        #expect(line.contains("no progress"))
        #expect(await lane.value == false)
        let drained = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(drained.first == true)
        #expect(budget.snapshot().peer("atlas")?.charged ?? 0 == 0)
        #expect(await host.connectedDeviceIDs().isEmpty)
        #expect(await host.hasConnection(deviceID: "atlas") == false)
        let reported = await poll { await ended.ended }
        #expect(reported == ["atlas"])

        await peer.client.disconnect()
        await host.stop()
    }

    @Test func aDrainingPauseIsNotClosedForNoProgress() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: 32 * Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let clock = ManualClock()
        let peer = await connectPausable(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "slow", clock: clock)

        peer.channel.holdsWrites(true)
        for index in 0..<3 {
            await bridge.push(.sessionUpdated(summary("u\(index)", titleBytes: 100 * 1024)))
        }
        _ = await peer.recorder.waitFor(Self.isUpdate("u2"))
        let paused = await poll { await peer.handler.backlogDiagnostics().bulkPaused ? [true] : [] }
        #expect(paused.first == true)

        // Some of the backlog is written inside every 100 s, though it never gets back to the
        // low-water mark: the link is slow, not stuck.
        for index in 3..<6 {
            clock.advance(by: .seconds(100))
            peer.channel.settleWrites()
            await bridge.push(.sessionUpdated(summary("u\(index)", titleBytes: 100 * 1024)))
            _ = await peer.recorder.waitFor(Self.isUpdate("u\(index)"))
            try await Task.sleep(for: .milliseconds(300))
            #expect(!peer.channel.isClosed)
        }
        #expect(await peer.handler.lastShedLine == nil)

        await peer.client.disconnect()
        await host.stop()
    }

    @Test func closingTwiceReleasesOnceAndReportsTheDeviceOnce() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: 32 * Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let ended = EndedDevices()
        await host.setPeerConnectionsEndedHandler { await ended.note($0) }
        // One device, two connections (a redial overlapping its old link).
        let deviceKey = DeviceIdentity()
        let first = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "shared", clientIdentity: deviceKey)
        let second = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "shared", clientIdentity: deviceKey)
        first.channel.holdsWrites(true)
        second.channel.holdsWrites(true)
        await bridge.push(.sessionUpdated(summary("a", titleBytes: 64 * 1024)))
        _ = await first.recorder.waitFor(Self.isUpdate("a"))
        _ = await second.recorder.waitFor(Self.isUpdate("a"))
        let heldBySecond = try #require(second.channel.outboundBacklogBytes)

        // The first connection closes from two places at once: its bytes go back once, and the
        // device, still on its second connection, is not reported.
        async let closeA: Void = first.handler.close()
        async let closeB: Void = first.handler.close()
        _ = await (closeA, closeB)
        await first.handler.close()
        let remaining = await poll {
            budget.snapshot().peer("shared")?.charged == heldBySecond ? [true] : []
        }
        #expect(remaining.first == true)
        #expect(await host.hasConnection(deviceID: "shared"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await ended.ended.isEmpty)

        // The last one closes twice: the account is back at zero, not below, and the device is
        // reported once.
        await second.handler.close()
        await second.handler.close()
        let drained = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(drained.first == true)
        #expect(budget.snapshot().processReserved == 0)
        #expect(await host.hasConnection(deviceID: "shared") == false)
        let reported = await poll { await ended.ended }
        try await Task.sleep(for: .milliseconds(100))
        #expect(reported == ["shared"])
        #expect(await ended.ended == ["shared"])

        await first.client.disconnect()
        await second.client.disconnect()
        await host.stop()
    }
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

    @Test func aSingleOverCapEventEndsTheStreamUnavailableNeverComplete() async throws {
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let events = [
            Self.event(1, textBytes: 1_024),
            Self.event(2, textBytes: 1_024),
            Self.event(3, textBytes: WireFraming.maxFrameSize + 1),
            Self.event(4, textBytes: 1_024),
        ]
        let bridge = TranscriptBridge(transcripts: [Self.overCapSession: events])
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let peer = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas")

        await peer.client.send(.fetchTranscript(TranscriptFetch(
            requestID: "huge", sessionID: Self.overCapSession, afterSeq: 0)))
        let replies = await transcriptReplies(peer)

        var delivered: [UInt64] = []
        for reply in replies {
            if case .transcriptChunk(let chunk) = reply { delivered += chunk.events.map(\.seq) }
        }
        // Everything before the oversize event, nothing after it, and no completion.
        #expect(delivered == [1, 2])
        guard case .transcriptUnavailable(let unavailable) = replies.last else {
            Issue.record("expected transcriptUnavailable, got \(String(describing: replies.last))")
            return
        }
        #expect(unavailable.requestID == "huge")
        #expect(unavailable.reason == .internalError)
        // The connection stays: the next request is answered.
        await peer.client.send(.listSessions)
        _ = await peer.recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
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
    private static let longSession = SessionID(rawValue: "long-transcript")

    /// The server end of a `MemoryChannel` pair whose transport writes one queued frame every
    /// `interval`: every frame is delivered at once, but stays in the backlog until its turn. It
    /// records, at every send, how many large frames (transcript batches) were unwritten.
    private final class DrainingChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let backlog = OutboundBacklog()
        private let lock = NSLock()
        private var queue: [Int] = []
        private var closed = false
        private var largeInFlightPeak = 0
        private var largeFramesSent = 0
        private let largeFrameBytes: Int
        private var drainTask: Task<Void, Never>?
        /// With `deliversOnDrain`, the frames behind `queue`, in the same order: a frame reaches
        /// the peer when the transport writes it, as over a real link, not when it is queued.
        /// Otherwise the peer's unbounded inbound stream would hold every frame the stream sent
        /// at once, and the test would measure its own receiver.
        private var held: [Data] = []
        private let deliversOnDrain: Bool
        /// Once set, the transport still writes every frame (the backlog drains as before) but
        /// the peer is handed none: a receiver-less run, measuring the sending side alone.
        private var discards = false

        init(
            _ inner: MemoryChannel, largeFrameBytes: Int, interval: Duration,
            deliversOnDrain: Bool = false
        ) {
            self.inner = inner
            self.largeFrameBytes = largeFrameBytes
            self.deliversOnDrain = deliversOnDrain
            drainTask = Task { [backlog, lock, inner] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    let head = lock.withLock { () -> (size: Int, frame: Data?)? in
                        guard !self.queue.isEmpty else { return nil }
                        let size = self.queue.removeFirst()
                        let frame = self.deliversOnDrain ? self.held.removeFirst() : nil
                        return (size, self.discards ? nil : frame)
                    }
                    if let head {
                        if let frame = head.frame { inner.send(frame) }
                        backlog.written(head.size)
                    }
                }
            }
        }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { backlog.bytes }
        var peakLargeFramesInFlight: Int { lock.withLock { largeInFlightPeak } }
        var largeFramesSentCount: Int { lock.withLock { largeFramesSent } }

        /// From here the peer receives nothing (needs `deliversOnDrain`).
        func discardDeliveries() { lock.withLock { discards = true } }

        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            let framed = frame.count + 4
            lock.withLock {
                queue.append(framed)
                if deliversOnDrain { held.append(frame) }
                if framed >= largeFrameBytes { largeFramesSent += 1 }
                largeInFlightPeak = max(
                    largeInFlightPeak, queue.filter { $0 >= largeFrameBytes }.count)
            }
            backlog.enqueued(framed)
            let queued = backlog.bytes
            lock.withLock { backlogPeak = max(backlogPeak, queued) }
            if !deliversOnDrain { inner.send(frame) }
        }
        private var backlogPeak = 0
        var peakBacklogBytes: Int { lock.withLock { backlogPeak } }
        func close() {
            lock.withLock { closed = true }
            drainTask?.cancel()
            backlog.close()
            inner.close()
        }
    }

    /// A file cursor that reports the largest batch it ever handed out.
    private actor CountingSource: TranscriptEventSource {
        private let inner: any TranscriptEventSource
        private(set) var largestBatch = 0
        private(set) var batches = 0

        init(_ inner: any TranscriptEventSource) { self.inner = inner }

        func nextBatch(maxEvents: Int) async throws -> [AgentEvent] {
            let batch = try await inner.nextBatch(maxEvents: maxEvents)
            largestBatch = max(largestBatch, batch.count)
            if !batch.isEmpty { batches += 1 }
            return batch
        }
    }

    /// Serves one transcript file through a cursor.
    private actor CursorBridge: SyncHostBridge {
        let hostInfo = HostInfo(hostID: "cursor-host", hostName: "Cursor Mac")
        let capabilities = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true)
        let modelCatalog = WireModelCatalog.empty

        private let url: URL
        private let sessionID: SessionID
        private(set) var source: CountingSource?

        init(url: URL, sessionID: SessionID) {
            self.url = url
            self.sessionID = sessionID
        }

        func transcriptSource(_ id: SessionID, afterSeq: UInt64) async -> TranscriptServe? {
            guard id == sessionID,
                  let cursor = try? TranscriptEventCursor(url: url, afterSeq: afterSeq)
            else { return nil }
            let counting = CountingSource(cursor)
            source = counting
            return TranscriptServe(
                header: try? TranscriptReader(url: url).readHeader(), revertEpoch: 1,
                events: counting)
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

    /// Writes a canonical transcript of `count` events (header line, then one line per event).
    /// The transcript file's event `seq`: written from here, and compared against as it arrives.
    private static func longEvent(_ seq: Int) -> AgentEvent {
        AgentEvent(
            sessionID: longSession, seq: UInt64(seq),
            at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: "reply \(seq) " + String(repeating: "y", count: 200),
                isPartial: false)))
    }

    private static func writeTranscript(count: Int, to url: URL) throws {
        let writerEncoder = JSONEncoder()
        writerEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        writerEncoder.dateEncodingStrategy = .iso8601
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var out = try writerEncoder.encode(SessionHeader(
            sessionID: longSession, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000)))
        out.append(0x0A)
        for seq in 1...count {
            out.append(try writerEncoder.encode(longEvent(seq)))
            out.append(0x0A)
            if out.count > 1 << 20 {
                try handle.write(contentsOf: out)
                out.removeAll(keepingCapacity: true)
            }
        }
        try handle.write(contentsOf: out)
    }

    /// The footprint at named stages of a run, each as a signed delta in bytes from where the
    /// run began (Darwin; nothing is recorded elsewhere). Printed as one line, so a linear climb
    /// over the batches reads differently from a step at the start.
    private final class FootprintStages: @unchecked Sendable {
        private let lock = NSLock()
        private let start = HydrangeaProcessMemory.current()?.physFootprintBytes
        private var stages: [String] = []

        func mark(_ label: String) {
            guard let start, let now = HydrangeaProcessMemory.current()?.physFootprintBytes
            else { return }
            let delta = Int64(now) - Int64(start)
            lock.withLock { stages.append("\(label)=\(delta)") }
        }

        var line: String {
            lock.withLock { stages.isEmpty ? "n/a" : stages.joined(separator: " ") }
        }
    }

    /// Samples the footprint beside the registry every 20 ms until cancelled: the peak over
    /// `baseline`, whether the fetch's task was ever registered, and the stage marks at the
    /// stream's creation and as the 10th, 20th, 50th, 80th and 100th batches are queued.
    private static func sampleFetch(
        channel: DrainingChannel, stages: FootprintStages, baseline: UInt64?
    ) -> Task<(peak: UInt64?, sawTask: Bool), Never> {
        Task {
            var peak = baseline
            var sawTask = false
            var marks = [10, 20, 50, 80, 100][...]
            while !Task.isCancelled {
                if let now = HydrangeaProcessMemory.current()?.physFootprintBytes {
                    peak = max(peak ?? now, now)
                }
                if !sawTask, HydrangeaActiveTasks.shared.names.contains(where: {
                    $0.hasPrefix("transcript-fetch session=\(Self.longSession.rawValue.prefix(8))")
                }) {
                    sawTask = true
                    stages.mark("streamStarted")
                }
                while let next = marks.first, channel.largeFramesSentCount >= next {
                    stages.mark("batch\(next)")
                    marks = marks.dropFirst()
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return (peak, sawTask)
        }
    }

    /// A host serving `url` through a `DrainingChannel` that delivers on drain, and a client
    /// paired and ready on the other end.
    private func connectLongTranscriptClient(
        url: URL
    ) async throws -> (
        host: SyncHost, bridge: CursorBridge, channel: DrainingChannel, client: SyncClient,
        recorder: EventRecorder
    ) {
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = CursorBridge(url: url, sessionID: Self.longSession)
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        // A 500-event batch of these is ~150 KB; control frames are a few KB. The transport
        // writes a frame every 60 ms, slower than a batch is read and encoded (~35 ms in a
        // debug build), so the stream is ready before the link is and the in-flight bound is
        // what holds it.
        // Frames reach the client as the transport writes them, so the receiving side is bounded
        // by the same drain and what is measured is the stream's own footprint.
        let channel = DrainingChannel(
            serverCh, largeFrameBytes: 32 * 1024, interval: .milliseconds(60),
            deliversOnDrain: true)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            budget: budget)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "atlas", deviceLabel: "atlas",
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, bridge, channel, client, recorder)
    }

    /// The same 50,000-event fetch with no receiver: once the client is ready, the transport
    /// still writes every frame at its pace but hands the peer none, so the client decodes and
    /// holds nothing. Prints the staged footprint of the sending side alone; compare with
    /// `aFiftyThousandEventTranscriptStreams…` to see whether the growth is the receiver's, a
    /// per-batch retention in the stream (it would climb through the batch stages), or a step
    /// at the start (the file write, the cursor's first read).
    @Test func aFiftyThousandEventTranscriptWithNoReceiverShowsWhereTheFootprintGrows()
        async throws
    {
        let stages = FootprintStages()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-fetch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("transcript.jsonl")
        try Self.writeTranscript(count: 50_000, to: url)
        stages.mark("fileWritten")

        let (host, bridge, channel, client, _) = try await connectLongTranscriptClient(url: url)
        stages.mark("clientReady")
        channel.discardDeliveries()
        HydrangeaMallocPressureRelief.run(reason: "bounded-fetch-test baseline")
        stages.mark("baselineAfterRelief")
        let baseline = HydrangeaProcessMemory.current()?.physFootprintBytes
        let sampler = Self.sampleFetch(channel: channel, stages: stages, baseline: baseline)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "long", sessionID: Self.longSession, afterSeq: 0)))
        let drained = await poll(timeout: .seconds(120)) {
            channel.largeFramesSentCount == 100 ? [true] : []
        }
        #expect(drained.first == true)
        // The stream ends right after its last batch is queued; the transport drains the last
        // two frames over the next ~120 ms.
        let taskName = "transcript-fetch session=\(Self.longSession.rawValue.prefix(8))"
        let cleared = await poll(timeout: .seconds(30)) {
            HydrangeaActiveTasks.shared.names.contains(taskName) ? [] : [true]
        }
        #expect(cleared.first == true)
        sampler.cancel()
        let (peak, sawTask) = await sampler.value
        stages.mark("streamEnded")
        HydrangeaMallocPressureRelief.run(reason: "bounded-fetch-test after the stream")
        stages.mark("afterRelief")

        #expect(sawTask)
        #expect(channel.peakLargeFramesInFlight <= 2)
        let source = try #require(await bridge.source)
        #expect(await source.batches == 100)
        let delta = baseline.flatMap { base in peak.map { $0 > base ? $0 - base : 0 } }
        print(
            "bounded transcript fetch (no receiver): batches=\(channel.largeFramesSentCount) "
                + "peakBatchesInFlight=\(channel.peakLargeFramesInFlight) "
                + "peakFootprintDeltaBytes=\(delta.map(String.init) ?? "n/a") "
                + "stagesDeltaBytes: \(stages.line)")

        await client.disconnect()
        await host.stop()
    }

    @Test func aFiftyThousandEventTranscriptStreamsFromItsFileWithAtMostTwoBatchesInFlight()
        async throws
    {
        let stages = FootprintStages()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-fetch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("transcript.jsonl")
        let eventCount = 50_000
        try Self.writeTranscript(count: eventCount, to: url)
        stages.mark("fileWritten")
        // The file decodes to exactly what was written (the cursor's equivalence with `read()` is
        // `TranscriptCursorReaderTests`'); checked on a sample so the test adds no second full
        // decode to the load it puts on the suite.
        let head = try await TranscriptEventCursor(url: url).nextBatch(maxEvents: 3)
        #expect(head == (1...3).map(Self.longEvent))
        stages.mark("headSampleRead")

        let (host, bridge, channel, client, recorder) = try await connectLongTranscriptClient(url: url)
        stages.mark("clientReady")

        // Footprint while the fetch runs (Darwin; nil elsewhere), sampled beside the registry.
        // The baseline is taken once the file is written and the generator's state is small, after
        // the heap the writer freed has been handed back, so only the fetch's own growth counts.
        HydrangeaMallocPressureRelief.run(reason: "bounded-fetch-test baseline")
        stages.mark("baselineAfterRelief")
        let baseline = HydrangeaProcessMemory.current()?.physFootprintBytes
        let sampler = Self.sampleFetch(channel: channel, stages: stages, baseline: baseline)

        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "long", sessionID: Self.longSession, afterSeq: 0)))
        var received = 0
        var mismatches = 0
        var batchIndexes: [Int] = []
        var complete: TranscriptFetchComplete?
        while complete == nil {
            let reply = await recorder.waitFor { event in
                switch event {
                case .transcriptChunk, .transcriptFetchComplete, .transcriptUnavailable: true
                default: false
                }
            }
            switch reply {
            case .transcriptChunk(let chunk):
                batchIndexes.append(chunk.batchIndex)
                // Compared as they arrive and dropped, so the test holds no second copy.
                for event in chunk.events {
                    received += 1
                    if received > eventCount || event != Self.longEvent(received) { mismatches += 1 }
                }
            case .transcriptFetchComplete(let done):
                complete = done
            default:
                Issue.record("unexpected \(reply)")
                complete = TranscriptFetchComplete(
                    requestID: "long", sessionID: Self.longSession, throughSeq: 0,
                    headerJSON: nil, revertEpoch: nil)
            }
        }
        sampler.cancel()
        let (peak, sawTask) = await sampler.value
        stages.mark("completeReceived")

        #expect(received == eventCount)
        #expect(mismatches == 0)
        #expect(complete?.throughSeq == 50_000)
        #expect(complete?.headerJSON != nil)
        #expect(batchIndexes == Array(0..<100))
        // Never more than two batches encoded at once: one draining, one behind it.
        #expect(channel.largeFramesSentCount == 100)
        #expect(channel.peakLargeFramesInFlight <= 2)
        #expect(channel.peakLargeFramesInFlight >= 1)
        // The source held one batch at a time, never the history.
        let source = try #require(await bridge.source)
        #expect(await source.largestBatch == TranscriptChunk.maxEventsPerBatch)
        #expect(await source.batches == 100)
        #expect(sawTask)
        // Cleared once the stream ends (other suites' fetches may still be registered).
        let taskName = "transcript-fetch session=\(Self.longSession.rawValue.prefix(8))"
        let cleared = await poll {
            HydrangeaActiveTasks.shared.names.contains(taskName) ? [] : [true]
        }
        #expect(cleared.first == true)
        let delta = baseline.flatMap { base in peak.map { $0 > base ? $0 - base : 0 } }
        print(
            "bounded transcript fetch: events=50000 batches=\(channel.largeFramesSentCount) "
                + "peakBatchesInFlight=\(channel.peakLargeFramesInFlight) "
                + "peakBacklogBytes=\(channel.peakBacklogBytes) "
                + "largestDecodedBatch=\(await source.largestBatch) "
                + "peakFootprintDeltaBytes=\(delta.map(String.init) ?? "n/a")")
        HydrangeaMallocPressureRelief.run(reason: "bounded-fetch-test after the stream")
        stages.mark("afterRelief")
        print("bounded transcript fetch stagesDeltaBytes: \(stages.line)")
        // The serial verification run (`swift test --no-parallel`) sets it; the figures are process-wide.
        if let delta, ProcessInfo.processInfo.environment["HYDRANGEA_MEMORY_BUDGETS"] == "1" {
            // The whole history decoded is ~30 MB here; the stream holds a few batches.
            #expect(delta < 24 * UInt64(Self.mebibyte))
        }

        await client.disconnect()
        await host.stop()
    }
}

// MARK: - The transcript drain bound is per stream

/// A stream waits for its own previous batch to be written (its position in the connection's
/// queue), never for the whole connection's backlog: steady lane traffic or an earlier stream's
/// frames behind it do not hold it, and a link that writes nothing holds it only for the cap.
extension SyncHostBudgetTests {
    /// What the client received of each fetch.
    private actor FetchReplyLog {
        private(set) var batchIndexes: [String: [Int]] = [:]
        private(set) var eventCounts: [String: Int] = [:]
        private(set) var completed: [String: TranscriptFetchComplete] = [:]
        private(set) var unavailable: [String] = []
        private(set) var isReady = false

        func consume(_ stream: AsyncStream<SyncClient.Event>) {
            Task { [weak self] in
                for await event in stream { await self?.record(event) }
            }
        }

        private func record(_ event: SyncClient.Event) {
            switch event {
            case .ready: isReady = true
            case .transcriptChunk(let chunk):
                batchIndexes[chunk.requestID, default: []].append(chunk.batchIndex)
                eventCounts[chunk.requestID, default: 0] += chunk.events.count
            case .transcriptFetchComplete(let done): completed[done.requestID] = done
            case .transcriptUnavailable(let refusal): unavailable.append(refusal.requestID)
            default: break
            }
        }
    }

    private struct FetchRig {
        let host: SyncHost
        let client: SyncClient
        let channel: DrainingChannel
        let handler: ConnectionHandler
        let log: FetchReplyLog
        let directory: URL

        func stop() async {
            await client.disconnect()
            await handler.close()
            await host.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// A paired connection over a `DrainingChannel` serving a transcript of `eventCount` events
    /// (500 per batch, ~150 KB each).
    private func fetchRig(eventCount: Int, interval: Duration) async throws -> FetchRig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drain-bound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("transcript.jsonl")
        try Self.writeTranscript(count: eventCount, to: url)
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = CursorBridge(url: url, sessionID: Self.longSession)
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let channel = DrainingChannel(serverCh, largeFrameBytes: 32 * 1024, interval: interval)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            budget: budget)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "drain", deviceLabel: "drain",
            scopeClaim: .control)
        let log = FetchReplyLog()
        await log.consume(client.start())
        let ready = await poll(timeout: .seconds(10)) { await log.isReady ? [true] : [] }
        #expect(ready == [true])
        return FetchRig(
            host: host, client: client, channel: channel, handler: handler, log: log,
            directory: directory)
    }

    private static func laneSummary(_ index: Int) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: "lane-\(index)"), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running,
            title: String(repeating: "l", count: 24 * 1024), branch: "nucleic/lane-\(index)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// Two fetches while other traffic keeps the connection's backlog above what one batch
    /// added: a closed loop tops the queue up to 260 KB with 24 KB frames, so the whole-connection
    /// bound (`backlog <= previousFrameBytes`, ~150 KB) would never be met and each fetch would
    /// stall behind the 10 ms poll. Each waits only for its own earlier frame, so both finish
    /// inside the drain cap, in order, with at most the two batches in flight a stream allows
    /// (plus one the previous fetch left queued).
    @Test func twoTranscriptStreamsUnderSteadyLaneTrafficBothFinishWithinTheDrainCap() async throws {
        let rig = try await fetchRig(eventCount: 2_000, interval: .milliseconds(10))
        let lane = Task { [channel = rig.channel, handler = rig.handler] in
            var index = 0
            while !Task.isCancelled {
                if (channel.outboundBacklogBytes ?? 0) < 260_000 {
                    index += 1
                    await handler.deliver(.sessionUpdated(Self.laneSummary(index)))
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let started = ContinuousClock.now
        for requestID in ["first", "second"] {
            await rig.client.send(.fetchTranscript(TranscriptFetch(
                requestID: requestID, sessionID: Self.longSession, afterSeq: 0)))
        }
        let finished = await poll(timeout: .seconds(30)) { () -> [Int] in
            await rig.log.completed.count == 2 ? [2] : []
        }
        let elapsed = started.duration(to: .now)
        lane.cancel()

        #expect(finished == [2])
        #expect(elapsed < ConnectionHandler.transcriptDrainWaitCap)
        #expect(await rig.log.unavailable.isEmpty)
        for requestID in ["first", "second"] {
            #expect(await rig.log.batchIndexes[requestID] == [0, 1, 2, 3])
            #expect(await rig.log.eventCounts[requestID] == 2_000)
            #expect(await rig.log.completed[requestID]?.throughSeq == 2_000)
        }
        #expect(rig.channel.peakLargeFramesInFlight <= 3)
        await rig.stop()
    }

    /// A link that writes none of what it was handed holds a stream for the cap per batch, then
    /// the stream goes on under the bulk watermarks: all four batches arrive while nothing has
    /// been written, instead of the stream polling forever behind its first.
    @Test func aStreamWaitingOnADeadLinkGoesOnAfterTheDrainCap() async throws {
        let rig = try await fetchRig(eventCount: 2_000, interval: .seconds(3_600))
        await rig.handler.setTranscriptDrainWaitCap(.milliseconds(200))
        let started = ContinuousClock.now
        await rig.client.send(.fetchTranscript(TranscriptFetch(
            requestID: "dead", sessionID: Self.longSession, afterSeq: 0)))
        let finished = await poll(timeout: .seconds(20)) { () -> [Int] in
            await rig.log.completed["dead"] != nil ? [1] : []
        }
        let elapsed = started.duration(to: .now)

        #expect(finished == [1])
        #expect(await rig.log.batchIndexes["dead"] == [0, 1, 2, 3])
        #expect(await rig.log.eventCounts["dead"] == 2_000)
        // The first batch goes at once; each later one waited out the cap.
        #expect(elapsed >= .milliseconds(3 * 200 - 100))
        // Nothing was ever written, so every batch is still charged to the backlog.
        #expect((rig.channel.outboundBacklogBytes ?? 0) > 400_000)
        await rig.stop()
    }
}

// MARK: - The drain gate stays armed when the link drains during the encode

extension SyncHostBudgetTests {
    /// A channel whose transport, as the first batch is handed over, writes that batch's size out
    /// of what was queued before it (earlier traffic), then writes nothing more. The backlog the
    /// stream reads around that send is then no larger than the one before it, though most of what
    /// was ahead of the frame is still unwritten.
    private final class DrainsDuringFirstBatchChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let backlog = OutboundBacklog()
        private let lock = NSLock()
        private var largeFrames = 0
        private let largeFrameBytes: Int

        init(_ inner: MemoryChannel, largeFrameBytes: Int) {
            self.inner = inner
            self.largeFrameBytes = largeFrameBytes
        }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { backlog.bytes }
        var largeFramesSentCount: Int { lock.withLock { largeFrames } }

        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            let framed = frame.count + 4
            if framed >= largeFrameBytes {
                let first = lock.withLock { () -> Bool in
                    largeFrames += 1
                    return largeFrames == 1
                }
                if first { backlog.written(framed) }
            }
            backlog.enqueued(framed)
            inner.send(frame)
        }
        func close() {
            backlog.close()
            inner.close()
        }
    }

    /// The first batch goes out while the transport writes as many bytes as the batch is long, so
    /// the backlog afterwards is not larger than before the send, yet ~340 KB of earlier traffic
    /// is still unwritten ahead of it. The stream still records where that batch began, so the
    /// batch after it waits for that traffic instead of going out unbounded: with the link
    /// writing nothing more, only the first batch is out after a while.
    @Test func aLinkThatDrainsDuringTheEncodeStillHoldsTheNextBatch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drain-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("transcript.jsonl")
        try Self.writeTranscript(count: 2_000, to: url)
        let budget = OutboundByteBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = CursorBridge(url: url, sessionID: Self.longSession)
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let channel = DrainsDuringFirstBatchChannel(serverCh, largeFrameBytes: 32 * 1024)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            budget: budget)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "gate", deviceLabel: "gate",
            scopeClaim: .control)
        let log = FetchReplyLog()
        await log.consume(client.start())
        let ready = await poll(timeout: .seconds(10)) { await log.isReady ? [true] : [] }
        #expect(ready == [true])

        // Earlier traffic, none of it written: each frame is under the large-frame size.
        for index in 1...20 { await handler.deliver(.sessionUpdated(Self.laneSummary(index))) }
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "gate", sessionID: Self.longSession, afterSeq: 0)))
        let firstOut = await poll(timeout: .seconds(10)) {
            channel.largeFramesSentCount >= 1 ? [true] : []
        }
        #expect(firstOut == [true])
        // Well inside the 5 s drain cap: the second batch is held behind the unwritten traffic.
        try? await Task.sleep(for: .milliseconds(500))
        #expect(channel.largeFramesSentCount == 1)

        await client.disconnect()
        await handler.close()
        await host.stop()
    }

    /// The 1035 soak's five lanes re-attaching together every 12 minutes: another lane's reset
    /// burst took the connection over its bulk high-water mark, and every lane's frame, a
    /// ~100-byte keepalive included, waited behind the gate; their followers heard nothing for
    /// their whole stall allowance. A header-only frame goes through while the gate is paused,
    /// and a frame with ops still waits for it.
    @Test func aHeaderOnlyLaneFrameIsSentWhileTheBulkGateIsPaused() async throws {
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.mebibyte, peerLimit: 32 * Self.mebibyte,
            processHeadroom: 0, peerHeadroom: 0)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = LaneSinkBridge()
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        let clock = ManualClock()
        let peer = await connectPausable(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "atlas", clock: clock)
        let received = ReceivedLaneFrames()
        await peer.client.setLaneFrameSink { await received.append($0) }

        let subject = LaneSubject.session(sessionID: SessionID(rawValue: "quiet-lane"))
        await peer.client.send(.laneFollow(LaneFollowRequest(subject: subject, role: .standby)))
        let sinks = await poll { await bridge.sink(for: subject).map { [$0] } ?? [] }
        let sink = try #require(sinks.first)

        // The peer stops reading: 200 KiB queue past the 64 KiB mark and bulk streams pause.
        peer.channel.holdsWrites(true)
        await bridge.push(.sessionUpdated(summary("u0", titleBytes: 200 * 1024)))
        _ = await peer.recorder.waitFor(Self.isUpdate("u0"))
        let paused = await poll { await peer.handler.backlogDiagnostics().bulkPaused ? [true] : [] }
        #expect(paused.first == true)

        // A keepalive: header only. It is sent at once.
        let keepalive = LaneFrame(subject: subject, epoch: 1, frameSeq: 1)
        #expect(keepalive.isHeaderOnly)
        let keepaliveSent = Task { await sink(keepalive) }
        let arrived = await poll { await received.seqs.contains(1) ? [true] : [] }
        #expect(arrived.first == true)
        #expect(await keepaliveSent.value == true)

        // Ops are bulk: held behind the gate until the backlog is back at the low-water mark.
        let ops = LaneFrame(
            subject: subject, epoch: 1, frameSeq: 2, sealedOps: Data(repeating: 7, count: 64),
            opSeqRange: 1...1)
        #expect(!ops.isHeaderOnly)
        let opsSent = Task { await sink(ops) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await received.seqs == [1])
        peer.channel.settleWrites()
        let released = await poll { await received.seqs.contains(2) ? [true] : [] }
        #expect(released.first == true)
        #expect(await opsSent.value == true)

        await peer.client.disconnect()
        await host.stop()
    }

    private actor ReceivedLaneFrames {
        private(set) var seqs: [UInt64] = []
        func append(_ frame: LaneFrame) { seqs.append(frame.frameSeq) }
    }

    /// A bridge that hands the test each lane's sink, as a node's per-follower outbox holds it.
    private actor LaneSinkBridge: SyncHostBridge {
        let hostInfo = HostInfo(hostID: "lane-sink-host", hostName: "Lane Sink Mac")
        let capabilities = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true,
            canFollowLanes: true)
        let modelCatalog = WireModelCatalog.empty
        private var sinks: [LaneSubject: @Sendable (LaneFrame) async -> Bool] = [:]
        private var continuation: AsyncStream<HostBroadcast>.Continuation?

        func laneFollow(
            _ request: LaneFollowRequest, from peer: SyncLanePeer,
            sink: @escaping @Sendable (LaneFrame) async -> Bool
        ) async {
            sinks[request.subject] = sink
        }
        func sink(for subject: LaneSubject) -> (@Sendable (LaneFrame) async -> Bool)? {
            sinks[subject]
        }
        func broadcasts() -> AsyncStream<HostBroadcast> { AsyncStream { continuation = $0 } }
        func push(_ broadcast: HostBroadcast) { continuation?.yield(broadcast) }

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
    }
}
