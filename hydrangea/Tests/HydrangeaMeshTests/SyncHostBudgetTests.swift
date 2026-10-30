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
