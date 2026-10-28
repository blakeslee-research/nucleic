import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Memory brief G (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, M4) at the mesh level: one host,
/// several real clients, a private small `OutboundByteBudget`, and links that write only when the
/// test says how many bytes the link carries. A peer that cannot keep up must hit its own caps and
/// nobody else's: it is shed on control overshoot (and only then), its transcript streams wait on
/// the budget, a lane producer that reserves first is held without being shed, and the peers that
/// keep up see every message in order, in bounded time. The budget's own peaks are the evidence:
/// `forcedGrowths == 0` and no peer or process peak above its limit, whatever the interleaving.
@Suite struct SyncHostBudgetSoakTests {
    private static let mebibyte = 1024 * 1024

    /// 16 MiB per process, 8 MiB per peer; bulk (transcript batches, lane frames) stops 2 MiB
    /// (peer) and 4 MiB (process) short of those, control (messages, acks) uses the full limits.
    private func makeBudget(processMiB: Int = 16) -> OutboundByteBudget {
        OutboundByteBudget(
            processLimit: processMiB * Self.mebibyte, peerLimit: 8 * Self.mebibyte,
            processHeadroom: 4 * Self.mebibyte, peerHeadroom: 2 * Self.mebibyte)
    }

    // MARK: - The link

    /// The server end of a `MemoryChannel` pair as a transport with a write queue. While
    /// unthrottled it behaves like a link that keeps up (written at once). Throttled, every frame
    /// stays charged to the bound account, unwritten, until `drain(bytes:)` carries it — and is
    /// only then delivered to the client, in order.
    private final class ThrottledChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let tag: SyncTransportHint
        private let backlog = OutboundBacklog()
        private let lock = NSLock()
        private var throttled = false
        private var queue: [(frame: Data, framed: Int)] = []
        private var credit = 0
        private var closed = false

        init(_ inner: MemoryChannel, tag: SyncTransportHint) {
            self.inner = inner
            self.tag = tag
        }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { tag }
        var outboundBacklogBytes: Int? { backlog.bytes }
        var isClosed: Bool { lock.withLock { closed } }
        var queuedFrames: Int { lock.withLock { queue.count } }

        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func frames() -> AsyncStream<Data> { inner.frames() }

        func setThrottled(_ value: Bool) {
            lock.withLock { throttled = value }
            if !value { drain(bytes: .max) }
        }

        func send(_ frame: Data) {
            let framed = frame.count + 4
            backlog.enqueued(framed)
            let held = lock.withLock { () -> Bool in
                guard throttled else { return false }
                queue.append((frame, framed))
                return true
            }
            guard !held else { return }
            inner.send(frame)
            backlog.written(framed)
        }

        /// The link carries `bytes` more of the queue (what does not fit waits for the next
        /// drain). Returns the bytes written.
        @discardableResult
        func drain(bytes: Int) -> Int {
            lock.withLock {
                if bytes == .max { credit = .max } else if credit != .max { credit += bytes }
            }
            var written = 0
            while true {
                let next = lock.withLock { () -> (Data, Int)? in
                    guard let first = queue.first, first.framed <= credit else { return nil }
                    queue.removeFirst()
                    if credit != .max { credit -= first.framed }
                    return (first.frame, first.framed)
                }
                guard let (frame, framed) = next else { break }
                inner.send(frame)
                backlog.written(framed)
                written += framed
            }
            // A link cannot bank idle bandwidth.
            lock.withLock { if queue.isEmpty { credit = 0 } }
            return written
        }

        func close() {
            lock.withLock {
                closed = true
                queue.removeAll()
            }
            backlog.close()
            inner.close()
        }
    }

    // MARK: - The host's bridge

    /// Serves transcripts, takes lane follows (keeping each subject's sink for the test's
    /// producers), and pushes whatever broadcasts the test hands it.
    private actor SoakBridge: SyncHostBridge {
        static func event(_ sessionID: SessionID, _ seq: UInt64) -> AgentEvent {
            AgentEvent(
                sessionID: sessionID, seq: seq,
                at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
                backend: .claudeCode, nativeType: nil,
                kind: .assistantText(TextChunk(
                    messageID: "m\(seq)", text: String(repeating: "x", count: 3 * 1024),
                    isPartial: false)))
        }

        nonisolated let hostInfo = HostInfo(hostID: "soak-host", hostName: "Soak Mac")
        nonisolated let capabilities = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canSyncTranscripts: true,
            canFollowLanes: true)
        nonisolated let modelCatalog = WireModelCatalog.empty

        private let transcripts: [SessionID: [AgentEvent]]
        private var continuation: AsyncStream<HostBroadcast>.Continuation?
        private var sinks: [LaneSubject: @Sendable (LaneFrame) async -> Bool] = [:]

        init(transcripts: [SessionID: [AgentEvent]]) { self.transcripts = transcripts }

        func broadcasts() async -> AsyncStream<HostBroadcast> {
            AsyncStream { continuation = $0 }
        }
        var isSubscribed: Bool { continuation != nil }
        func push(_ broadcast: HostBroadcast) { continuation?.yield(broadcast) }

        func laneFollow(
            _ request: LaneFollowRequest, from peer: SyncLanePeer,
            sink: @escaping @Sendable (LaneFrame) async -> Bool
        ) async {
            sinks[request.subject] = sink
        }
        func sink(for subject: LaneSubject) -> (@Sendable (LaneFrame) async -> Bool)? {
            sinks[subject]
        }
        func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {}

        func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
            -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
            guard let events = transcripts[id] else { return nil }
            return (nil, 1, events.filter { $0.seq > afterSeq })
        }

        func sessionSummaries() async -> [WireSessionSummary] { [] }
        func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
        func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
        func resolveOwnedApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
        func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
        func interrupt(_ id: SessionID, reason: String?) async throws {}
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
        func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { false }
        func hydrangeaLockAcquire(_ request: HydrangeaLockRequest, from deviceID: String) async
            -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
        func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { false }
    }

    // MARK: - The devices

    /// Everything a client was handed, in arrival order.
    private actor Inbox {
        private(set) var events: [SyncClient.Event] = []
        private(set) var laneFrames: [LaneFrame] = []

        func consume(_ stream: AsyncStream<SyncClient.Event>) {
            Task { [weak self] in
                for await event in stream { await self?.record(event) }
            }
        }
        private func record(_ event: SyncClient.Event) { events.append(event) }
        func record(_ frame: LaneFrame) { laneFrames.append(frame) }

        /// The `u<n>` numbers of the session updates received, in order.
        var updateNumbers: [Int] {
            events.compactMap { event -> Int? in
                guard case .sessionUpdated(let summary) = event else { return nil }
                return Int(summary.sessionID.rawValue.dropFirst())
            }
        }
        func batches(of requestID: String) -> [Int] {
            events.compactMap { event -> Int? in
                guard case .transcriptChunk(let chunk) = event, chunk.requestID == requestID
                else { return nil }
                return chunk.batchIndex
            }
        }
        func completed(_ requestID: String) -> UInt64? {
            for case .transcriptFetchComplete(let done) in events where done.requestID == requestID {
                return done.throughSeq
            }
            return nil
        }
    }

    private struct Device {
        let id: String
        let client: SyncClient
        let channel: ThrottledChannel
        let handler: ConnectionHandler
        let inbox: Inbox
    }

    private func makeHost(
        bridge: any SyncHostBridge, identity: DeviceIdentity, store: any PairedDeviceStore,
        budget: OutboundByteBudget
    ) async throws -> SyncHost {
        let host = SyncHost(
            identity: identity, bridge: bridge, store: store,
            dedupGrace: .seconds(120), budget: budget)
        // A listener that accepts nothing: this subscribes the host to the bridge's broadcasts,
        // which the hand-built handlers below receive through `register`.
        try await host.start(listener: ManualListener())
        return host
    }

    private func connect(
        host: SyncHost, bridge: any SyncHostBridge, identity: DeviceIdentity,
        store: any PairedDeviceStore, budget: OutboundByteBudget, deviceID: String,
        transport: SyncTransportHint
    ) async -> Device {
        let payload = await host.beginPairing()
        let (clientEnd, serverEnd) = MemoryChannel.pair(transport: transport)
        let channel = ThrottledChannel(serverEnd, tag: transport)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            budget: budget)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientEnd, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: deviceID,
            scopeClaim: .control)
        let inbox = Inbox()
        let stream = await client.start()
        await inbox.consume(stream)
        await client.setLaneFrameSink { frame in await inbox.record(frame) }
        _ = await poll(timeout: .seconds(10)) {
            await inbox.events.contains { if case .ready = $0 { return true } else { return false } }
                ? [true] : []
        }
        return Device(id: deviceID, client: client, channel: channel, handler: handler, inbox: inbox)
    }

    private func summary(_ id: String, titleBytes: Int) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running,
            title: String(repeating: "t", count: titleBytes), branch: "nucleic/\(id)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// The budget's own record, for a failure message that carries the numbers.
    private func peaks(_ budget: OutboundByteBudget) -> Comment {
        let snapshot = budget.snapshot()
        let peers = snapshot.peers.map { "\($0.peer ?? "?")=\($0.peakCharged)" }.joined(separator: " ")
        return Comment(rawValue:
            "process peak \(snapshot.processPeakCharged)/\(budget.processLimit), peer peaks "
            + "[\(peers)]/\(budget.peerLimit), forcedGrowths \(snapshot.forcedGrowths), "
            + "charged \(snapshot.processCharged), waiters \(snapshot.waiters)")
    }

    private func expectWithinLimits(_ budget: OutboundByteBudget) {
        let snapshot = budget.snapshot()
        print("SyncHostBudgetSoak: \(peaks(budget).rawValue)")
        #expect(snapshot.forcedGrowths == 0, peaks(budget))
        #expect(snapshot.processPeakCharged <= budget.processLimit, peaks(budget))
        for peer in snapshot.peers {
            #expect(peer.peakCharged <= budget.peerLimit, peaks(budget))
        }
    }

    private static let transcriptIDs = (1...3).map { SessionID(rawValue: "soak-transcript-\($0)") }

    private func makeBridge() -> SoakBridge {
        // 1,200 events of ~3 KiB each: batches of 500, 500 and 200 (about 1.5, 1.5, 0.6 MiB).
        var transcripts: [SessionID: [AgentEvent]] = [:]
        for id in Self.transcriptIDs {
            transcripts[id] = (1...1200).map { SoakBridge.event(id, UInt64($0)) }
        }
        return SoakBridge(transcripts: transcripts)
    }

    private func fetchAll(_ device: Device, tag: String) async {
        for (index, id) in Self.transcriptIDs.enumerated() {
            await device.client.send(.fetchTranscript(TranscriptFetch(
                requestID: "\(tag)-\(index)", sessionID: id, afterSeq: 0)))
        }
    }

    private func flush(_ bridge: SoakBridge) async {
        _ = await poll { await bridge.isSubscribed ? [true] : [] }
    }

    // MARK: - A saturated peer

    /// With room for one saturated peer's bulk holdings (6 MiB) and a healthy peer's batch
    /// estimate (6 MiB) in the process allowance (24 - 4 MiB), the healthy fetches never notice.
    @Test func aSaturatedPeerIsShedAloneAndNeverStallsOrShedsTheHealthyOnes() async throws {
        let budget = makeBudget(processMiB: 24)
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = makeBridge()
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        await flush(bridge)
        let fast = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "fast", transport: .lan)
        let slow = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "slow", transport: .relay)

        // Phase 1: a link that keeps up. The first updates reach the slow device too.
        for index in 0..<10 {
            await bridge.push(.sessionUpdated(summary("u\(index)", titleBytes: 100 * 1024)))
        }
        _ = await poll { await slow.inbox.updateNumbers.count == 10 ? [true] : [] }
        #expect(await slow.inbox.updateNumbers == Array(0..<10))

        // Phase 2: its link stalls. Updates of 100 KiB pile up until it holds the best part of
        // its bulk allowance — still under its limit, nothing shed yet.
        slow.channel.setThrottled(true)
        var next = 10
        while (budget.snapshot().peer("slow")?.charged ?? 0) < 6 * Self.mebibyte, next < 300 {
            await bridge.push(.sessionUpdated(summary("u\(next)", titleBytes: 100 * 1024)))
            next += 1
            if next % 4 == 0 { await bridge.push(.dashboard(.empty)) }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await slow.handler.lastShedLine == nil)
        #expect(!slow.channel.isClosed)

        // Phase 3: the stalled device also asks for three transcripts. Each stream waits on its
        // allowance; none of them sheds it.
        await fetchAll(slow, tag: "slow")
        let waiting = await poll { budget.snapshot().peer("slow")?.waiters ?? 0 > 0 ? [true] : [] }
        #expect(waiting.first == true, peaks(budget))

        // The sample: the slow device's account sits at its bulk limit and has streams parked
        // on it while the healthy device's fetches run. They finish, in order, in bounded time —
        // the saturated peer cannot hold the shared process allowance.
        let sample = budget.snapshot()
        let slowAccount = try #require(sample.peer("slow"))
        #expect(slowAccount.charged >= budget.peerLimit - budget.peerHeadroom, peaks(budget))
        let began = ContinuousClock.now
        await fetchAll(fast, tag: "fast")
        let finished = await poll(timeout: .seconds(10)) {
            var done = 0
            for index in 0..<3 where await fast.inbox.completed("fast-\(index)") != nil { done += 1 }
            return done == 3 ? [true] : []
        }
        let elapsed = began.duration(to: .now)
        #expect(finished.first == true, peaks(budget))
        #expect(elapsed < .seconds(5), "healthy fetches took \(elapsed) with a saturated peer; \(peaks(budget))")
        for index in 0..<3 {
            #expect(await fast.inbox.batches(of: "fast-\(index)") == [0, 1, 2])
            #expect(await fast.inbox.completed("fast-\(index)") == 1200)
        }
        // The slow device's streams are still parked on the same budget; it has neither
        // received a batch beyond what its link let through nor been shed.
        #expect(await slow.handler.lastShedLine == nil)
        #expect(budget.snapshot().peer("slow")?.waiters ?? 0 > 0)

        // Phase 4: more control traffic than its allowance. It, and only it, is shed.
        while !slow.channel.isClosed, next < 400 {
            await bridge.push(.sessionUpdated(summary("u\(next)", titleBytes: 100 * 1024)))
            next += 1
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(slow.channel.isClosed, peaks(budget))
        let line = try #require(await slow.handler.lastShedLine)
        #expect(line.contains("peer budget 8 MiB"), Comment(rawValue: line))
        #expect(!line.contains("process budget"))

        // The healthy device saw every update, in order, and was never shed.
        let total = next
        let seen = await poll(timeout: .seconds(10)) {
            await fast.inbox.updateNumbers.count == total ? [true] : []
        }
        let receivedCount = await fast.inbox.updateNumbers.count
        #expect(seen.first == true, Comment(rawValue: "fast saw \(receivedCount) of \(total)"))
        #expect(await fast.inbox.updateNumbers == Array(0..<total))
        #expect(await fast.handler.lastShedLine == nil)
        #expect(!fast.channel.isClosed)
        #expect(await host.connectedDeviceIDs() == ["fast"])

        // What the slow device did receive is the head of the same sequence: nothing out of
        // order, nothing skipped, up to the shed.
        let delivered = await slow.inbox.updateNumbers
        #expect(delivered == Array(0..<delivered.count))
        #expect(delivered.count >= 10)

        // The shed connection's bytes went back, the parked streams woke and ended.
        let drained = await poll {
            let snapshot = budget.snapshot()
            return snapshot.peer("slow").map { $0.charged == 0 && $0.waiters == 0 } ?? true
                ? [true] : []
        }
        #expect(drained.first == true, peaks(budget))
        expectWithinLimits(budget)

        await fast.client.disconnect()
        await slow.client.disconnect()
        await host.stop()
        let zero = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(zero.first == true, peaks(budget))
        #expect(budget.snapshot().processReserved == 0, peaks(budget))
    }

    /// The edge of that isolation. With the process allowance only just above two bulk
    /// reservations (16 - 4 MiB against a 6 MiB estimate), one peer holding 6.5 MiB leaves no
    /// room for a healthy peer's transcript batch to be admitted: the healthy fetch waits — it is
    /// not shed, nothing is lost, the connection stays up and control traffic still flows — and
    /// completes in order the moment the saturated peer lets go of its bytes.
    @Test func aHealthyFetchWaitsOnAnExhaustedProcessAllowanceAndResumesWhenItIsFreed() async throws {
        let budget = makeBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = makeBridge()
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        await flush(bridge)
        let fast = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "fast", transport: .lan)
        let slow = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "slow", transport: .relay)

        slow.channel.setThrottled(true)
        var next = 0
        while (budget.snapshot().peer("slow")?.charged ?? 0) < 6 * Self.mebibyte + 512 * 1024, next < 300 {
            await bridge.push(.sessionUpdated(summary("u\(next)", titleBytes: 100 * 1024)))
            next += 1
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await slow.handler.lastShedLine == nil)

        await fetchAll(fast, tag: "fast")
        try await Task.sleep(for: .seconds(1))
        // Parked on the budget, not failed: no batch, no shed, control still reaches it.
        let parked = budget.snapshot()
        #expect(parked.peer("fast")?.waiters ?? 0 > 0, peaks(budget))
        #expect(await fast.inbox.batches(of: "fast-0").isEmpty)
        #expect(await fast.handler.lastShedLine == nil)
        await bridge.push(.sessionUpdated(summary("marker", titleBytes: 8)))
        let marker = await poll {
            await fast.inbox.events.contains {
                if case .sessionUpdated(let value) = $0 { return value.sessionID.rawValue == "marker" }
                return false
            } ? [true] : []
        }
        #expect(marker.first == true, peaks(budget))

        // The saturated peer's link catches up: its bytes go back and the fetches go through.
        slow.channel.setThrottled(false)
        let finished = await poll(timeout: .seconds(10)) {
            var done = 0
            for index in 0..<3 where await fast.inbox.completed("fast-\(index)") != nil { done += 1 }
            return done == 3 ? [true] : []
        }
        #expect(finished.first == true, peaks(budget))
        for index in 0..<3 {
            #expect(await fast.inbox.batches(of: "fast-\(index)") == [0, 1, 2])
            #expect(await fast.inbox.completed("fast-\(index)") == 1200)
        }
        #expect(await slow.handler.lastShedLine == nil)
        expectWithinLimits(budget)

        await fast.client.disconnect()
        await slow.client.disconnect()
        await host.stop()
        let zero = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(zero.first == true, peaks(budget))
    }

    // MARK: - Lane producers

    /// A lane producer that reserves before it produces — what the lane service does — feeds
    /// two lanes (a root and a session subject) to a device whose link is slow, while control
    /// traffic goes to it and to a healthy device. Nothing is shed, the slow device's charge
    /// never passes its limit, and every lane's frames arrive in order once the link carries them.
    @Test func reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed() async throws {
        let budget = makeBudget()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = makeBridge()
        let host = try await makeHost(bridge: bridge, identity: identity, store: store, budget: budget)
        await flush(bridge)
        let fast = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "fast", transport: .lan)
        let slow = await connect(
            host: host, bridge: bridge, identity: identity, store: store, budget: budget,
            deviceID: "slow-lan", transport: .lan)

        let root = LaneSubject.projectRoot(
            projectUUID: UUID(uuidString: "6B1A2C3D-0000-4000-8000-00000000A0A0")!,
            writerDeviceID: "owner-mac")
        let session = LaneSubject.session(sessionID: SessionID(rawValue: "soak-lane"))
        for subject in [root, session] {
            await slow.client.send(.laneFollow(LaneFollowRequest(
                subject: subject, role: .standby, ownerGeneration: 1, wantsCheckpoints: true)))
        }
        _ = await poll {
            let rootReady = await bridge.sink(for: root) != nil
            let sessionReady = await bridge.sink(for: session) != nil
            return rootReady && sessionReady ? [true] : []
        }
        let rootSink = try #require(await bridge.sink(for: root))
        let sessionSink = try #require(await bridge.sink(for: session))

        slow.channel.setThrottled(true)
        let account = budget.account(peer: "slow-lan")
        let framesPerLane = 24
        let payload = 256 * 1024
        let production = ProducerLog()

        // Each producer asks the budget for the frame first (retrying while it is refused),
        // then hands the frame to the connection's sink, which charges the link and returns.
        func produce(
            _ subject: LaneSubject, _ sink: @escaping @Sendable (LaneFrame) async -> Bool
        ) -> Task<Void, Never> {
            Task {
                var seq: UInt64 = 1
                let deadline = ContinuousClock.now.advanced(by: .seconds(40))
                while seq <= UInt64(framesPerLane), ContinuousClock.now < deadline {
                    guard let reservation = account.tryReserve(payload + 1024) else {
                        await production.refused()
                        try? await Task.sleep(for: .milliseconds(3))
                        continue
                    }
                    let accepted = await sink(LaneFrame(
                        subject: subject, epoch: 1, frameSeq: seq,
                        sealedOps: Data(repeating: UInt8(truncatingIfNeeded: seq), count: payload),
                        opSeqRange: seq...seq))
                    reservation.release()
                    guard accepted else { break }
                    seq += 1
                }
                await production.finished(seq - 1)
            }
        }
        let producers = [produce(root, rootSink), produce(session, sessionSink)]

        // The link first carries nothing: the producers fill the device's bulk allowance and
        // are refused. Then it carries 256 KiB every 5 ms, while control updates keep going to
        // both devices.
        var maxCharged = 0
        var update = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while await production.refusals == 0, ContinuousClock.now < deadline {
            await bridge.push(.sessionUpdated(summary("u\(update)", titleBytes: 4 * 1024)))
            update += 1
            maxCharged = max(maxCharged, account.charged)
            try await Task.sleep(for: .milliseconds(5))
        }
        let held = account.charged
        while await production.done < 2, ContinuousClock.now < deadline {
            await bridge.push(.sessionUpdated(summary("u\(update)", titleBytes: 4 * 1024)))
            update += 1
            slow.channel.drain(bytes: 256 * 1024)
            maxCharged = max(maxCharged, account.charged)
            try await Task.sleep(for: .milliseconds(5))
        }
        for producer in producers { await producer.value }
        slow.channel.setThrottled(false)
        let updates = update

        #expect(await production.done == 2, peaks(budget))
        #expect(await production.lastSeqs == [UInt64(framesPerLane), UInt64(framesPerLane)], peaks(budget))
        // The budget really did hold the producers back, and the link really was the bottleneck.
        #expect(await production.refusals > 0, peaks(budget))
        #expect(held > budget.peerLimit / 2, peaks(budget))
        #expect(maxCharged <= budget.peerLimit - budget.peerHeadroom + payload + 1024, peaks(budget))

        let expected = Array(1...UInt64(framesPerLane))
        let arrived = await poll(timeout: .seconds(10)) {
            await slow.inbox.laneFrames.count == 2 * framesPerLane ? [true] : []
        }
        #expect(arrived.first == true, peaks(budget))
        let frames = await slow.inbox.laneFrames
        #expect(frames.filter { $0.subject == root }.map(\.frameSeq) == expected)
        #expect(frames.filter { $0.subject == session }.map(\.frameSeq) == expected)

        // Neither device was shed; the healthy one saw every control update in order.
        #expect(await slow.handler.lastShedLine == nil, peaks(budget))
        #expect(await fast.handler.lastShedLine == nil, peaks(budget))
        let seen = await poll(timeout: .seconds(10)) {
            await fast.inbox.updateNumbers.count == updates ? [true] : []
        }
        #expect(seen.first == true)
        #expect(await fast.inbox.updateNumbers == Array(0..<updates))
        _ = await poll { await slow.inbox.updateNumbers.count == updates ? [true] : [] }
        #expect(await slow.inbox.updateNumbers == Array(0..<updates))
        #expect(Set(await host.connectedDeviceIDs()) == ["fast", "slow-lan"])
        expectWithinLimits(budget)

        await fast.client.disconnect()
        await slow.client.disconnect()
        await host.stop()
        let zero = await poll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(zero.first == true, peaks(budget))
        #expect(budget.snapshot().processReserved == 0, peaks(budget))
    }

    private actor ProducerLog {
        private(set) var done = 0
        private(set) var refusals = 0
        private(set) var lastSeqs: [UInt64] = []
        func refused() { refusals += 1 }
        func finished(_ seq: UInt64) {
            done += 1
            lastSeqs.append(seq)
        }
    }
}
