import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Outbound backpressure on the host side: a peer that keeps pinging but drains slower than the
/// host writes (the 2026-10-19 AWDL phone that grew the canary to a 99 GiB footprint) must not
/// make the host queue without bound. Wholesale snapshots the host pushes wait for the backlog and
/// go out once as a current copy, while an explicit `listSessions` is answered at once; bulk
/// streams pause above high water; past the limit the connection is closed only when nothing of
/// the backlog is written for the stall window (the 2026-10-22 backlog-shed reconnect loop), and
/// past the hard ceiling regardless.
@Suite struct SyncHostBackpressureTests {
    /// The server end of a `MemoryChannel` pair whose reported write backlog the test sets. With
    /// `countsSends`, every frame sent also adds to it, as a stalled transport's queue would.
    private final class BackloggedChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let countsSends: Bool
        private let lock = NSLock()
        private var backlog = 0
        private var closed = false

        init(_ inner: MemoryChannel, countsSends: Bool = false) {
            self.inner = inner
            self.countsSends = countsSends
        }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { lock.withLock { backlog } }
        var isClosed: Bool { lock.withLock { closed } }
        func setBacklog(_ bytes: Int) { lock.withLock { backlog = bytes } }

        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            if countsSends { lock.withLock { backlog += frame.count } }
            inner.send(frame)
        }
        func close() {
            lock.withLock { closed = true }
            inner.close()
        }
    }

    private func summary(_ id: String) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running, title: id, branch: "nucleic/\(id)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func connect(
        host: SyncHost, deviceID: String, countsSends: Bool = false
    ) async throws -> (SyncClient, BackloggedChannel, EventRecorder) {
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let server = BackloggedChannel(serverCh, countsSends: countsSends)
        try await host.start(listener: OneShotListener(server))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: "Phone",
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (client, server, recorder)
    }

    /// Frames arrive in order, so once a directly-sent `sessionUpdated` lands, anything the host
    /// queued before it has landed too.
    private func flush(
        _ bridge: FakeSyncBridge, _ recorder: EventRecorder, marker: WireSessionSummary
    ) async {
        await bridge.push(.sessionUpdated(marker))
        _ = await recorder.waitFor {
            if case .sessionUpdated(let value) = $0 { return value.sessionID == marker.sessionID }
            return false
        }
    }

    private static func isSessionList(_ event: SyncClient.Event) -> Bool {
        if case .sessionList = event { return true } else { return false }
    }
    private static func isDashboard(_ event: SyncClient.Event) -> Bool {
        if case .dashboard = event { return true } else { return false }
    }

    @Test func snapshotsWaitForTheBacklogThenSendOneCurrentCopy() async throws {
        let first = summary("s1")
        let second = summary("s2")
        let bridge = FakeSyncBridge(sessions: [first])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (client, server, recorder) = try await connect(host: host, deviceID: "iphone-slow")

        // The link falls behind. The viewer's own `listSessions` is still answered at once.
        server.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        await client.send(.listSessions)
        let answered = await recorder.waitFor(Self.isSessionList)
        guard case .sessionList(let current) = answered else { Issue.record("not a list"); return }
        #expect(current.map(\.sessionID.rawValue) == ["s1"])

        // A burst of the host's own wholesale snapshots (and a dashboard request) waits.
        await bridge.push(.sessionList([first]))
        await bridge.push(.sessionList([first]))
        await bridge.push(.dashboard(.empty))
        await client.send(.listDashboard)
        await bridge.setSessions([first, second])
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 3)
        await flush(bridge, recorder, marker: first)
        #expect(await recorder.hasBuffered(Self.isSessionList) == false)
        #expect(await recorder.hasBuffered(Self.isDashboard) == false)

        // It drains: exactly one list goes out, re-read from the bridge rather than the stale copy.
        server.setBacklog(0)
        let list = await recorder.waitFor(Self.isSessionList)
        guard case .sessionList(let summaries) = list else { Issue.record("not a list"); return }
        #expect(summaries.map(\.sessionID.rawValue) == ["s1", "s2"])
        _ = await recorder.waitFor(Self.isDashboard)
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 3)
        await flush(bridge, recorder, marker: second)
        #expect(await recorder.hasBuffered(Self.isSessionList) == false)
        #expect(await recorder.hasBuffered(Self.isDashboard) == false)
        #expect(await host.connectedDeviceIDs() == ["iphone-slow"])

        await client.disconnect()
        await host.stop()
    }

    @Test func snapshotsGoOutImmediatelyWhileTheLinkKeepsUp() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (client, server, recorder) = try await connect(host: host, deviceID: "iphone-fast")

        server.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes)  // at, not over, the mark
        await bridge.push(.sessionList([summary("s1")]))
        await bridge.push(.sessionList([summary("s1")]))
        _ = await recorder.waitFor(Self.isSessionList)
        _ = await recorder.waitFor(Self.isSessionList)

        await client.disconnect()
        await host.stop()
    }

    @Test func connectionPastTheBacklogLimitIsClosed() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            outboundBacklogLimit: 4096, outboundBacklogStallWindow: .milliseconds(300))
        let (client, server, _) = try await connect(host: host, deviceID: "iphone-stalled")
        #expect(await host.connectedDeviceIDs() == ["iphone-stalled"])

        // Still pinging (so the liveness watch is satisfied), but its queue is over the limit
        // and nothing of it is written.
        server.setBacklog(4097)
        await client.send(.ping)
        let gone = await poll { await host.connectedDeviceIDs().isEmpty ? [true] : [] }
        #expect(gone.first == true)
        #expect(server.isClosed)

        await client.disconnect()
        await host.stop()
    }

    // MARK: - The chat list under a bulk backlog (2026-10-22)

    @Test func listSessionsIsAnsweredUnderAHundredMiBBacklog() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1"), summary("s2")])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (client, server, recorder) = try await connect(host: host, deviceID: "atlas")

        // A bulk stream left 100 MiB queued: under the limit, far over every other mark.
        server.setBacklog(100 * 1024 * 1024)
        await client.send(.listSessions)
        let list = await recorder.waitFor(Self.isSessionList)
        guard case .sessionList(let summaries) = list else { Issue.record("not a list"); return }
        #expect(summaries.map(\.sessionID.rawValue) == ["s1", "s2"])

        // The host's own fan-out copy still waits for the backlog.
        await bridge.push(.sessionList([summary("s1")]))
        try await Task.sleep(for: ConnectionHandler.snapshotFlushInterval * 2)
        await flush(bridge, recorder, marker: summary("s1"))
        #expect(await recorder.hasBuffered(Self.isSessionList) == false)
        #expect(await host.connectedDeviceIDs() == ["atlas"])

        await client.disconnect()
        await host.stop()
    }

    // MARK: - The cutoff is a last resort (2026-10-22)

    @Test func theCutoffDoesNotFireWhileTheBacklogDrainsThenFiresOnceItStops() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let window: Duration = .milliseconds(300)
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            outboundBacklogLimit: 4096, outboundBacklogStallWindow: window)
        let (client, server, _) = try await connect(host: host, deviceID: "atlas-slow")

        // Over the limit (and under the 4x ceiling) for five windows, but written a little at a
        // time, like the 2.6 MB/s AWDL link: the connection stays.
        var backlog = 16_000
        server.setBacklog(backlog)
        await client.send(.ping)
        let draining = ContinuousClock.now
        while draining.duration(to: .now) < window * 5 {
            try await Task.sleep(for: .milliseconds(40))
            backlog -= 80
            server.setBacklog(backlog)
        }
        #expect(backlog > 4096)
        #expect(!server.isClosed)
        #expect(await host.connectedDeviceIDs() == ["atlas-slow"])

        // The link stops writing: after the window, the connection is closed.
        let stalled = ContinuousClock.now
        let gone = await poll { server.isClosed ? [true] : [] }
        #expect(gone.first == true)
        #expect(stalled.duration(to: .now) >= window - .milliseconds(50))

        await client.disconnect()
        await host.stop()
    }

    @Test func theHardCeilingClosesAConnectionEvenWhileItDrains() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            outboundBacklogLimit: 4096, outboundBacklogStallWindow: .seconds(30))
        let (client, server, _) = try await connect(host: host, deviceID: "iphone-flood")

        server.setBacklog(4096 * SyncHost.outboundBacklogHardLimitMultiplier + 1)
        await client.send(.ping)
        let gone = await poll { server.isClosed ? [true] : [] }
        #expect(gone.first == true)

        await client.disconnect()
        await host.stop()
    }

    /// Built by hand rather than through `SyncHost.accept`, so the test can read the line the
    /// handler logged when it shed the connection.
    @Test func aStuckConnectionIsClosedAfterTheWindowAndLogsWhatFilledIt() async throws {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let server = BackloggedChannel(serverCh, countsSends: true)
        let window: Duration = .milliseconds(300)
        let handler = ConnectionHandler(
            connection: server, bridge: bridge, identity: identity, store: store, host: host,
            outboundBacklogLimit: 4096, outboundStallWindow: window)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "atlas-stuck",
            deviceLabel: "Atlas")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        // Every frame sent now stays queued: none of it is ever written.
        server.setBacklog(4097)
        await client.send(.ping)
        await client.send(.listSessions)
        let stuck = ContinuousClock.now
        let gone = await poll { server.isClosed ? [true] : [] }
        #expect(gone.first == true)
        #expect(stuck.duration(to: .now) >= window - .milliseconds(50))

        let line = try #require(await handler.lastShedLine)
        #expect(line.contains("nothing written for"))
        #expect(line.contains("backlog "))
        #expect(line.contains("pong="))
        #expect(line.contains("sessionList="))
        #expect(!line.contains("s1"))  // kinds and sizes only, never payloads

        await client.disconnect()
        await host.stop()
    }

    @Test func theTallyNamesKindsLargestFirst() {
        #expect(ConnectionHandler.tally([:]) == "nothing")
        #expect(ConnectionHandler.tally(["events": 10, "laneFrame": 900, "pong": 10])
            == "laneFrame=900 events=10 pong=10")
        #expect(ConnectionHandler.kindName(.pong) == "pong")
        #expect(ConnectionHandler.kindName(.sessionList([])) == "sessionList")
    }

    // MARK: - Bulk streams pause above high water (2026-10-22)

    private static let highWater = 64 * 1024

    private func connectBulk(
        _ bridge: BulkServingBridge, deviceID: String
    ) async throws -> (SyncHost, SyncClient, BackloggedChannel, EventRecorder, LaneFrameBox) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            bulkBacklogHighWater: Self.highWater)
        let (client, server, recorder) = try await connect(host: host, deviceID: deviceID)
        let box = LaneFrameBox()
        await client.setLaneFrameSink { frame in await box.append(frame) }
        return (host, client, server, recorder, box)
    }

    private static func isTranscriptReply(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .transcriptChunk, .transcriptFetchComplete: return true
        default: return false
        }
    }

    @Test func aTranscriptFetchPausesAboveHighWaterAndResumesBelow() async throws {
        let session = SessionID(rawValue: "bulk-transcript")
        let events = (1...1200).map { BulkServingBridge.event(session, UInt64($0)) }
        let bridge = BulkServingBridge(transcripts: [session: events])
        let (host, client, server, recorder, _) = try await connectBulk(bridge, deviceID: "atlas")

        server.setBacklog(Self.highWater + 1)
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-1", sessionID: session, afterSeq: 0)))
        await client.send(.fetchTranscript(TranscriptFetch(
            requestID: "tx-2", sessionID: session, afterSeq: 1100)))
        // The message loop is not held: the chat list is answered while the fetches wait.
        await client.send(.listSessions)
        _ = await recorder.waitFor(Self.isSessionList)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await recorder.hasBuffered(Self.isTranscriptReply) == false)

        // Back at low water: every batch, in order, then the second fetch.
        server.setBacklog(Self.highWater / 2)
        // One line per reply, in arrival order: "<request>:<batch>:<first seq>" or "<request>:done".
        var replies: [String] = []
        while replies.last != "tx-2:done" {
            let reply = await recorder.waitFor(Self.isTranscriptReply)
            switch reply {
            case .transcriptChunk(let chunk):
                let first: UInt64 = chunk.events.first?.seq ?? 0
                replies.append("\(chunk.requestID):\(chunk.batchIndex):\(first)")
            case .transcriptFetchComplete(let complete):
                replies.append("\(complete.requestID):done")
            default:
                break
            }
        }
        let expected: [String] = [
            "tx-1:0:1", "tx-1:1:501", "tx-1:2:1001", "tx-1:done", "tx-2:0:1101", "tx-2:done",
        ]
        #expect(replies == expected)

        await client.disconnect()
        await host.stop()
    }

    @Test func laneFramesPauseAboveHighWaterAndResumeInOrderBelow() async throws {
        let bridge = BulkServingBridge(transcripts: [:], laneFrames: 40)
        let (host, client, server, _, box) = try await connectBulk(bridge, deviceID: "atlas")

        server.setBacklog(Self.highWater + 1)
        await client.send(.laneFollow(LaneFollowRequest(
            subject: BulkServingBridge.lane, role: .standby)))
        _ = await poll { await bridge.followed ? [true] : [] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await box.frames.isEmpty)
        // The lane's outbox is parked on its first frame, not draining into the queue.
        #expect(await bridge.framesHandedOff == 0)

        server.setBacklog(Self.highWater / 2)
        let frames = await box.wait(for: 40)
        let expectedSeqs: [UInt64] = Array(1...40)
        #expect(frames.map(\.frameSeq) == expectedSeqs)
        #expect(await bridge.framesHandedOff == 40)

        await client.disconnect()
        await host.stop()
    }
}

/// Frames a client's lane sink received, in order.
private actor LaneFrameBox {
    private(set) var frames: [LaneFrame] = []
    func append(_ frame: LaneFrame) { frames.append(frame) }
    func wait(for count: Int, timeout: Duration = .seconds(5)) async -> [LaneFrame] {
        let deadline = ContinuousClock.now + timeout
        while frames.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return frames
    }
}

/// A host with bulk to send: transcripts for `fetchTranscript`, and one lane whose frames a
/// separate task hands to the connection's sink one at a time, as a node's per-follower outbox
/// does (so a frame the sink holds holds every later one).
private actor BulkServingBridge: SyncHostBridge {
    static let lane = LaneSubject.session(sessionID: SessionID(rawValue: "bulk-lane"))

    static func event(_ sessionID: SessionID, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(
                messageID: "m\(seq)", text: "line \(seq)", isPartial: false)))
    }

    let hostInfo = HostInfo(hostID: "bulk-host", hostName: "Bulk Mac")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canSyncTranscripts: true,
        canFollowLanes: true)
    let modelCatalog = WireModelCatalog.empty

    private let transcripts: [SessionID: [AgentEvent]]
    private let laneFrames: Int
    private(set) var followed = false
    private(set) var framesHandedOff = 0

    init(transcripts: [SessionID: [AgentEvent]], laneFrames: Int = 0) {
        self.transcripts = transcripts
        self.laneFrames = laneFrames
    }

    func laneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        followed = true
        let count = laneFrames
        guard count > 0 else { return }
        Task {
            for seq in 1...UInt64(count) {
                // A payload, so the frame is not header-only: a keepalive never waits for
                // capacity (`ConnectionHandler`'s lane sink), and these must.
                guard await sink(LaneFrame(
                    subject: request.subject, epoch: 1, frameSeq: seq,
                    sealedOps: Data([UInt8(truncatingIfNeeded: seq)]), opSeqRange: seq...seq))
                else { return }
                await self.handedOff()
            }
        }
    }

    private func handedOff() { framesHandedOff += 1 }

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
