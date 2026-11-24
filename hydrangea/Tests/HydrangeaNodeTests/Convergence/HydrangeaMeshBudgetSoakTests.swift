import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// Memory brief G (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, M1–M4) with every layer in the
/// loop: a real `SyncHost` over a small private `OutboundByteBudget`, a real `HydrangeaNodeLanes`
/// owner serving a root lane and a session lane through the host's lane verbs, and two real
/// `SyncClient` devices applying the frames to real replicas. The slow device's link writes only
/// when the test says, so its backlog, the lane outbox reservations and the transcript streams
/// all draw on the one allowance of that device. The healthy device must neither see the
/// slow one's pressure nor be shed by it; the slow one must park, be reset explicitly rather
/// than get a hole, and converge once its link carries what is left. The numbers come from
/// the budget's own peaks, and the node's queue snapshot must show the parked outbox while the
/// link is stuck.
@Suite(.serialized) struct HydrangeaMeshBudgetSoakTests {
    static let ownerID = "owner-mac"
    static let projectUUID = UUID(uuidString: "6B1A2C3D-0000-4000-8000-00000000C0DE")!
    static let sessionID = SessionID(rawValue: "soak-lane-chat")
    static let root = LaneSubject.projectRoot(projectUUID: projectUUID, writerDeviceID: ownerID)
    static let session = LaneSubject.session(sessionID: sessionID)
    static let transcriptID = SessionID(rawValue: "soak-transcript")
    static let MiB = 1024 * 1024

    /// Production's proportions scaled down: bulk (lane frames, transcript batches) stops 5 MiB
    /// (peer) and 9 MiB (process) short of the limits; control uses them whole.
    static func makeBudget() -> OutboundByteBudget {
        OutboundByteBudget(
            processLimit: 32 * MiB, peerLimit: 12 * MiB,
            processHeadroom: 9 * MiB, peerHeadroom: 5 * MiB)
    }

    // MARK: - The slow link

    /// The server end of an in-memory frame pipe as a transport with a write queue. Unthrottled
    /// it writes at once; throttled, every frame stays charged to the bound account until
    /// `drain(bytes:)` carries it, and only then reaches the client, in order.
    final class SoakChannel: FrameChannel, @unchecked Sendable {
        private let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private weak var peer: SoakChannel?
        private let tag: SyncTransportHint
        private let backlog = OutboundBacklog()
        private let lock = NSLock()
        private var throttled = false
        private var queue: [(frame: Data, framed: Int)] = []
        private var credit = 0
        private var closed = false
        let peerDescription: String

        private init(name: String, tag: SyncTransportHint) {
            peerDescription = name
            self.tag = tag
            (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        }

        /// The pair's strong reference to the other end lives with the returned tuple.
        private var partner: SoakChannel?
        static func pair(tag: SyncTransportHint = .lan) -> (client: SoakChannel, server: SoakChannel) {
            let client = SoakChannel(name: "client", tag: tag)
            let server = SoakChannel(name: "server", tag: tag)
            client.partner = server
            server.partner = client
            client.peer = server
            server.peer = client
            return (client, server)
        }

        var transport: SyncTransportHint? { tag }
        var outboundBacklogBytes: Int? { backlog.bytes }
        var isClosed: Bool { lock.withLock { closed } }
        func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }
        func frames() -> AsyncStream<Data> { stream }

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
            peer?.continuation.yield(frame)
            backlog.written(framed)
        }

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
                peer?.continuation.yield(frame)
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
            continuation.finish()
            peer?.continuation.finish()
        }
    }

    // MARK: - The host's bridge

    /// The host's bridge: lane verbs go to the owner's lane service, transcripts are served from
    /// memory, and the test pushes whatever broadcasts it wants.
    actor SoakBridge: SyncHostBridge {
        nonisolated let hostInfo = HostInfo(hostID: "soak-host", hostName: "Soak Mac")
        nonisolated let capabilities = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canSyncTranscripts: true,
            canFollowLanes: true)
        nonisolated let modelCatalog = WireModelCatalog.empty

        private let lanes: HydrangeaNodeLanes
        private let transcript: [AgentEvent]
        private var continuation: AsyncStream<HostBroadcast>.Continuation?

        init(lanes: HydrangeaNodeLanes, transcriptEvents: Int) {
            self.lanes = lanes
            transcript = (1...transcriptEvents).map { seq in
                AgentEvent(
                    sessionID: HydrangeaMeshBudgetSoakTests.transcriptID, seq: UInt64(seq),
                    at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
                    backend: .claudeCode, nativeType: nil,
                    kind: .assistantText(TextChunk(
                        messageID: "m\(seq)", text: String(repeating: "x", count: 3 * 1024),
                        isPartial: false)))
            }
        }

        func broadcasts() async -> AsyncStream<HostBroadcast> { AsyncStream { continuation = $0 } }
        var isSubscribed: Bool { continuation != nil }
        func push(_ broadcast: HostBroadcast) { continuation?.yield(broadcast) }

        func laneFollow(
            _ request: LaneFollowRequest, from peer: SyncLanePeer,
            sink: @escaping @Sendable (LaneFrame) async -> Bool
        ) async {
            await lanes.serve(request, from: peer, sink: sink)
        }
        func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {
            await lanes.receiveAck(ack, from: peer)
        }

        func transcriptEvents(_ id: SessionID, afterSeq: UInt64) async
            -> (header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent])? {
            guard id == HydrangeaMeshBudgetSoakTests.transcriptID else { return nil }
            return (nil, 1, transcript.filter { $0.seq > afterSeq })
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

    // MARK: - The owner

    /// The owner's side: a root lane (a git checkout) and a session lane (another), on one
    /// virtual clock, with the injected budget.
    struct Owner {
        let lanes: HydrangeaNodeLanes
        let clock: HydrangeaDrillVirtualClock
        let rootPath: String
        let sessionPath: String
        let container: String

        static func make(budget: OutboundByteBudget, ringBytes: Int, standby: String) async throws -> Owner {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("mesh-soak-\(UUID().uuidString)")
            let rootPath = (container as NSString).appendingPathComponent("root")
            let sessionPath = (container as NSString).appendingPathComponent("session")
            for path in [rootPath, sessionPath] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                try await GitRunner().checked(["init", "-q", "-b", "main"], in: path)
                try Data("# soak\n".utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent("README.md"))
            }
            let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
            let delegate = LaneTestDelegate()
            delegate.setProjects([HydrangeaConvergenceProject(
                projectID: "p", name: "Project", projectUUID: projectUUID, rootPath: rootPath)])
            delegate.setWorktree(
                HydrangeaSessionWorktree(
                    sessionID: sessionID, path: sessionPath, branch: "main",
                    projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: standby),
                for: sessionID)
            let key = LaneTestMesh.key
            var environment = HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { HydrangeaMeshBudgetSoakTests.ownerID },
                standbyDeviceID: { standby },
                laneKey: { _, _ in key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent("state")),
                connectedPeerIDs: { [] },
                sendFollow: { _, _ in false },
                sendAck: { _, _ in false },
                installFrameHandler: { $0 ?? 1 },
                log: { _ in })
            environment.outboundBudget = budget
            environment.ringBytes = ringBytes
            return Owner(
                lanes: HydrangeaNodeLanes(environment: environment), clock: clock,
                rootPath: rootPath, sessionPath: sessionPath, container: container)
        }

        func write(_ path: String, in tree: String, _ data: Data) throws {
            try data.write(to: URL(fileURLWithPath: tree).appendingPathComponent(path))
        }

        /// Lets the scan pick the trees up: without a watcher the owner lists them every 2 s.
        func scan() async {
            clock.advance(by: .seconds(2))
            await lanes.tick()
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    // MARK: - The devices

    /// A follower device: a real client whose lane frames are applied to one replica per
    /// subject, in order, with its acks and re-attaches going back over the same connection.
    actor Follower {
        let deviceID: String
        private let container: URL
        private var client: SyncClient?
        private var replicas: [LaneSubject: LaneReplica] = [:]
        private var roles: [LaneSubject: LaneFollowRole] = [:]
        private let sealer = LaneSealer(key: LaneTestMesh.key)
        private var lastFrameSeq: [LaneSubject: UInt64] = [:]
        private var lastCursor: [LaneSubject: LaneCursor] = [:]
        private(set) var resets: [LaneSubject: Int] = [:]
        private(set) var attaches: [LaneSubject: Int] = [:]
        private(set) var violations: [String] = []

        init(deviceID: String, container: String) {
            self.deviceID = deviceID
            self.container = URL(fileURLWithPath: container).appendingPathComponent("follower-\(deviceID)")
        }

        func bind(_ client: SyncClient) { self.client = client }

        func follow(_ subject: LaneSubject, role: LaneFollowRole) async {
            roles[subject] = role
            if replicas[subject] == nil {
                let dir = container.appendingPathComponent(String(replicas.count))
                replicas[subject] = LaneReplica(
                    subject: subject, treeRoot: dir.appendingPathComponent("tree"),
                    stateRoot: dir.appendingPathComponent("state"),
                    cache: LaneChunkCache(directory: dir.appendingPathComponent("chunks")))
            }
            await attach(subject)
        }

        private func attach(_ subject: LaneSubject) async {
            guard let client, let replica = replicas[subject] else { return }
            attaches[subject, default: 0] += 1
            await client.send(.laneFollow(LaneFollowRequest(
                subject: subject, role: roles[subject] ?? .follower, ownerGeneration: nil,
                cursor: replica.cursor, wantsCheckpoints: true)))
        }

        func receive(_ frame: LaneFrame) async {
            guard let replica = replicas[frame.subject] else { return }
            let subject = frame.subject
            if frame.end == nil {
                // Numbering continues across re-attaches: whatever a superseded outbox dropped
                // leaves a gap, never a step back.
                if frame.frameSeq <= (lastFrameSeq[subject] ?? 0) {
                    violations.append("\(deviceID): frame \(frame.frameSeq) after \(lastFrameSeq[subject] ?? 0)")
                }
                lastFrameSeq[subject] = max(lastFrameSeq[subject] ?? 0, frame.frameSeq)
            }
            if frame.reset != nil { resets[subject, default: 0] += 1 }
            let receipt = replica.receive(frame, sealer: sealer)
            if let cursor = replica.cursor, let last = lastCursor[subject], cursor.epoch == last.epoch,
                cursor.opSeq < last.opSeq
            {
                violations.append("\(deviceID): applied op \(cursor.opSeq) after \(last.opSeq)")
            }
            if let cursor = replica.cursor { lastCursor[subject] = cursor }
            if let ack = receipt.ack { await client?.send(.laneAck(ack)) }
            if receipt.reattach {
                if receipt.resetRequired { replica.dropCursor() }
                await attach(subject)
            }
        }

        func treeID(_ subject: LaneSubject) -> String? { replicas[subject]?.treeID }
        func treeRoot(_ subject: LaneSubject) -> URL? { replicas[subject]?.treeRoot }
        func resetCount(_ subject: LaneSubject) -> Int { resets[subject] ?? 0 }
    }

    /// Everything a client was handed besides lane frames.
    actor Inbox {
        private(set) var events: [SyncClient.Event] = []
        func consume(_ stream: AsyncStream<SyncClient.Event>) {
            Task { [weak self] in
                for await event in stream { await self?.record(event) }
            }
        }
        private func record(_ event: SyncClient.Event) { events.append(event) }

        var hasWelcome: Bool {
            events.contains { if case .ready = $0 { return true } else { return false } }
        }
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

    struct Device {
        let id: String
        let client: SyncClient
        let channel: SoakChannel
        let handler: ConnectionHandler
        let inbox: Inbox
        let follower: Follower
    }

    // MARK: - Fixture

    struct Mesh {
        let budget: OutboundByteBudget
        let owner: Owner
        let bridge: SoakBridge
        let host: SyncHost
        let identity: DeviceIdentity
        let store: InMemoryPairedDeviceStore

        static func make(
            ringBytes: Int = MiB, transcriptEvents: Int = 1_200, standby: String = "slow-mac"
        ) async throws -> Mesh {
            let budget = makeBudget()
            let owner = try await Owner.make(budget: budget, ringBytes: ringBytes, standby: standby)
            let bridge = SoakBridge(lanes: owner.lanes, transcriptEvents: transcriptEvents)
            let identity = DeviceIdentity()
            let store = InMemoryPairedDeviceStore()
            let host = SyncHost(
                identity: identity, bridge: bridge, store: store,
                dedupGrace: .seconds(120), budget: budget)
            // A listener that accepts nothing: this subscribes the host to the bridge's
            // broadcasts, which the hand-built handlers below receive through `register`.
            try await host.start(listener: SoakListener())
            _ = await soakPoll { await bridge.isSubscribed ? [true] : [] }
            return Mesh(budget: budget, owner: owner, bridge: bridge, host: host, identity: identity, store: store)
        }

        func connect(_ deviceID: String) async -> Device {
            let payload = await host.beginPairing()
            let (clientEnd, serverEnd) = SoakChannel.pair()
            let handler = ConnectionHandler(
                connection: serverEnd, bridge: bridge, identity: identity, store: store, host: host,
                budget: budget)
            Task { await handler.run() }
            let client = SyncClient(
                channel: clientEnd, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
                mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: deviceID,
                scopeClaim: .control,
                clientCaps: WireClientCapabilities(mesh: 1, canReceiveStepEvents: true))
            let inbox = Inbox()
            let follower = Follower(deviceID: deviceID, container: owner.container)
            await follower.bind(client)
            await inbox.consume(await client.start())
            await client.setLaneFrameSink { frame in await follower.receive(frame) }
            _ = await soakPoll(timeout: .seconds(10)) { await inbox.hasWelcome ? [true] : [] }
            return Device(
                id: deviceID, client: client, channel: serverEnd, handler: handler, inbox: inbox,
                follower: follower)
        }

        func cleanup() async {
            await host.stop()
            await owner.lanes.stop()
            owner.cleanup()
        }
    }

    final class SoakListener: SyncListener, @unchecked Sendable {
        func start() throws -> AsyncStream<any FrameChannel> { AsyncStream { _ in } }
        func stop() {}
    }

    // MARK: - Helpers

    static func soakPoll<C: Collection>(
        timeout: Duration = .seconds(3), every interval: Duration = .milliseconds(10),
        _ read: @Sendable () async -> C
    ) async -> C {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let value = await read()
            if !value.isEmpty { return value }
            try? await Task.sleep(for: interval)
        }
        return await read()
    }

    /// Distinct bytes per seed (no two chunks alike, so nothing dedupes away).
    static func blob(_ seed: Int, bytes: Int) -> Data {
        var state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        var words = [UInt64](repeating: 0, count: bytes / 8)
        for index in words.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[index] = state
        }
        return words.withUnsafeBytes { Data($0) }
    }

    /// Lets the drains, acks, grants and the client round trips in flight run.
    static func settle() async {
        for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    static func summary(_ id: String, titleBytes: Int) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running,
            title: String(repeating: "t", count: titleBytes), branch: "nucleic/\(id)",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// The node's queue snapshot, from the same sources `HydrangeaNode.queueDiagnostics()` reads
    /// (its lane service's outboxes and its server host's connections).
    static func queueDiagnostics(_ mesh: Mesh) async -> HydrangeaQueueDiagnostics {
        HydrangeaQueueDiagnostics.make(
            outboxes: await mesh.owner.lanes.outboxDiagnostics(),
            connections: await mesh.host.connectionBacklogDiagnostics())
    }

    static func peaks(_ budget: OutboundByteBudget) -> Comment {
        let snapshot = budget.snapshot()
        let peers = snapshot.peers.map { "\($0.peer ?? "?")=\($0.peakCharged)" }.joined(separator: " ")
        return Comment(rawValue:
            "process peak \(snapshot.processPeakCharged)/\(budget.processLimit), peer peaks "
            + "[\(peers)]/\(budget.peerLimit), forcedGrowths \(snapshot.forcedGrowths), "
            + "charged \(snapshot.processCharged), reserved \(snapshot.processReserved), "
            + "waiters \(snapshot.waiters)")
    }

    static func fetch(_ device: Device, _ requestID: String) async {
        await device.client.send(.fetchTranscript(TranscriptFetch(
            requestID: requestID, sessionID: transcriptID, afterSeq: 0)))
    }

    // MARK: - The soak

    @Test func aSlowFollowerParksIsResetExplicitlyAndConvergesWhileAHealthyOneNeverNoticesIt() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.owner.cleanup() }
        let budget = mesh.budget
        let fast = await mesh.connect("fast-mac")
        let slow = await mesh.connect("slow-mac")

        // Both follow the root lane; the slow device is also the session's designated standby.
        await fast.follower.follow(Self.root, role: .follower)
        await slow.follower.follow(Self.root, role: .follower)
        await slow.follower.follow(Self.session, role: .standby)
        await Self.settle()
        slow.channel.setThrottled(true)

        var peakParked = 0
        var peakReserved = 0
        var saturated: HydrangeaQueueDiagnostics?
        var fastFetchTimes: [Duration] = []
        var sent = 0
        var fetches: [String] = []
        for round in 0..<40 {
            try mesh.owner.write("capture-\(round).bin", in: mesh.owner.rootPath, Self.blob(round, bytes: 512 * 1024))
            try mesh.owner.write("note-\(round).bin", in: mesh.owner.sessionPath, Self.blob(1_000 + round, bytes: 256 * 1024))
            await mesh.owner.scan()
            // 64 KiB a round against ~768 KiB captured: unadmitted, its link would hold ~25 MiB.
            slow.channel.drain(bytes: 64 * 1024)
            await mesh.bridge.push(.sessionUpdated(Self.summary("u\(sent)", titleBytes: 4 * 1024)))
            sent += 1
            if round % 8 == 3 {
                // Both devices fetch the transcript: the slow device's stream waits on the budget
                // its lanes already draw on; the healthy device's finishes in bounded time.
                let id = "fetch-\(round)"
                fetches.append(id)
                await Self.fetch(slow, id)
                let began = ContinuousClock.now
                await Self.fetch(fast, id)
                // 30 s, not a tight bound: on a loaded two-core machine this fetch has taken 6 to 25 s,
                // so the wait only has to tell "slow" from "never" (the slow device stays throttled
                // the whole time, so a wedge shared with it would never finish).
                let done = await Self.soakPoll(timeout: .seconds(30)) {
                    await fast.inbox.completed(id) != nil ? [true] : []
                }
                fastFetchTimes.append(began.duration(to: .now))
                #expect(done.first == true, Self.peaks(budget))
            }
            await Self.settle()
            let snapshot = await Self.queueDiagnostics(mesh)
            peakParked = max(peakParked, snapshot.laneOutboxesParked)
            if snapshot.laneOutboxReservedBytes > peakReserved { peakReserved = snapshot.laneOutboxReservedBytes }
            if snapshot.laneOutboxesParked > 0, snapshot.connectionBacklogBytes > 0,
                (saturated?.laneOutboxesParked ?? 0) < snapshot.laneOutboxesParked
            {
                saturated = snapshot
            }
        }

        let updates = sent

        // While the link was stuck the snapshot showed it: parked outboxes, bytes held on the
        // budget, a connection backlog — and the footprint line says so.
        let stuck = try #require(saturated, "no sample had a parked outbox; \(Self.peaks(budget).rawValue)")
        #expect(peakParked >= 1)
        #expect(stuck.laneOutboxesParked >= 1)
        #expect(stuck.connectionsReportingBacklog >= 2)
        #expect(stuck.connectionBacklogBytes > 0)
        #expect(
            stuck.summary.hasSuffix(
                "outboxReservedBytes=\(stuck.laneOutboxReservedBytes) outboxesParked=\(stuck.laneOutboxesParked)"),
            Comment(rawValue: stuck.summary))
        #expect(stuck.topPeers.contains { $0.peer.contains("slow") || $0.bytes > 0 })
        let slowPeak = budget.snapshot().peer("slow-mac")?.peakCharged ?? 0
        #expect(slowPeak > 0, Self.peaks(budget))

        // The healthy device was never held back: its fetches were quick, it was never shed, and
        // every control update reached it in order.
        for time in fastFetchTimes {
            // Same 30 s as the poll above, for the same reason (machine speed, not the slow device).
            #expect(time < .seconds(30), "a healthy fetch took \(time); \(Self.peaks(budget).rawValue)")
        }
        #expect(await fast.handler.lastShedLine == nil, Self.peaks(budget))
        #expect(!fast.channel.isClosed)
        let fastSaw = await Self.soakPoll(timeout: .seconds(30)) {
            await fast.inbox.updateNumbers.count == updates ? [true] : []
        }
        #expect(fastSaw.first == true)
        #expect(await fast.inbox.updateNumbers == Array(0..<updates))
        // Nor is the slow one shed: its lanes were held by the budget, not the host's backstop.
        #expect(await slow.handler.lastShedLine == nil, Self.peaks(budget))

        // The slow link comes back. Everything it was owed arrives, the lanes catch it up
        // (with an explicit reset where the ring no longer held its place) and it converges.
        slow.channel.setThrottled(false)
        // A wall-clock deadline, not an iteration count: each pass is eight 5 ms sleeps plus the
        // work, so a count only measured machine speed (a loaded run needs 260 to 570+ passes).
        var converged = false
        let convergeStart = ContinuousClock.now
        let convergeDeadline = convergeStart.advanced(by: .seconds(120))
        var lastRoots = "no pass ran"
        while ContinuousClock.now < convergeDeadline {
            await Self.settle()
            let rootTree = await mesh.owner.lanes.servedTreeID(Self.root)
            let sessionTree = await mesh.owner.lanes.servedTreeID(Self.session)
            let fastRoot = await fast.follower.treeID(Self.root)
            let slowRoot = await slow.follower.treeID(Self.root)
            let slowSession = await slow.follower.treeID(Self.session)
            if rootTree != nil, sessionTree != nil, fastRoot == rootTree, slowRoot == rootTree,
                slowSession == sessionTree
            {
                converged = true
                break
            }
            lastRoots = "owner root \(String(describing: rootTree)), owner session "
                + "\(String(describing: sessionTree)); fast root \(String(describing: fastRoot)); "
                + "slow root \(String(describing: slowRoot)), slow session \(String(describing: slowSession))"
            mesh.owner.clock.advance(by: .seconds(1))
            await mesh.owner.lanes.tick()
        }
        #expect(
            converged,
            Comment(rawValue: "no convergence after waiting \(convergeStart.duration(to: .now)); "
                + "trees at the end: \(lastRoots); \(Self.peaks(budget).rawValue)"))

        // The budget never went over a limit, at any instant: the peaks are the budget's own.
        let final = budget.snapshot()
        print("HydrangeaMeshBudgetSoak: \(Self.peaks(budget).rawValue); peakParked \(peakParked), "
            + "peakReserved \(peakReserved)")
        #expect(final.forcedGrowths == 0, Self.peaks(budget))
        #expect(final.processPeakCharged <= budget.processLimit, Self.peaks(budget))
        for peer in final.peers { #expect(peer.peakCharged <= budget.peerLimit, Self.peaks(budget)) }

        // Order and explicit resets. The healthy device took its first reset and then every
        // capture; the slow one fell behind the 1 MiB ring and was reset again, not given a hole.
        #expect(await fast.follower.violations.isEmpty)
        #expect(await slow.follower.violations.isEmpty)
        #expect(await fast.follower.resetCount(Self.root) == 1)
        #expect(await slow.follower.resetCount(Self.root) >= 2)
        let stats = try #require(await mesh.owner.lanes.servedStats(Self.root))
        #expect(stats.budgetResets >= 1)
        let lanes = await mesh.owner.lanes.stats
        #expect(lanes.outboxParks >= 1)
        #expect(lanes.outboxReadmits >= 1)

        // The trees are the owner's, byte for byte.
        for index in [0, 17, 39] {
            let expected = Self.blob(index, bytes: 512 * 1024)
            for follower in [fast.follower, slow.follower] {
                let tree = try #require(await follower.treeRoot(Self.root))
                #expect(FileManager.default.contents(
                    atPath: tree.appendingPathComponent("capture-\(index).bin").path) == expected)
            }
            let session = try #require(await slow.follower.treeRoot(Self.session))
            #expect(FileManager.default.contents(
                atPath: session.appendingPathComponent("note-\(index).bin").path)
                == Self.blob(1_000 + index, bytes: 256 * 1024))
        }

        // The slow device's transcript fetches, held on the same budget, finish in batch order.
        for id in fetches {
            let done = await Self.soakPoll(timeout: .seconds(20)) {
                await slow.inbox.completed(id) != nil ? [true] : []
            }
            #expect(done.first == true, Comment(rawValue: "slow fetch \(id) never completed; \(Self.peaks(budget).rawValue)"))
            #expect(await slow.inbox.batches(of: id) == [0, 1, 2])
            #expect(await slow.inbox.completed(id) == 1_200)
            #expect(await fast.inbox.batches(of: id) == [0, 1, 2])
        }
        let slowSaw = await Self.soakPoll(timeout: .seconds(10)) {
            await slow.inbox.updateNumbers.count == updates ? [true] : []
        }
        #expect(slowSaw.first == true)
        #expect(await slow.inbox.updateNumbers == Array(0..<updates))

        // Everything written and nothing produced: the budget and the snapshot are back at zero.
        let quiet = await Self.soakPoll(timeout: .seconds(10)) {
            let snapshot = await Self.queueDiagnostics(mesh)
            let accounts = budget.snapshot()
            return snapshot.laneOutboxReservedBytes == 0 && snapshot.laneOutboxesParked == 0
                && snapshot.connectionBacklogBytes == 0 && accounts.processCharged == 0
                && accounts.processReserved == 0 && accounts.waiters == 0 ? [true] : []
        }
        #expect(quiet.first == true, Self.peaks(budget))
        let after = await Self.queueDiagnostics(mesh)
        #expect(after.summary.hasSuffix("outboxReservedBytes=0 outboxesParked=0"), Comment(rawValue: after.summary))
        let outboxes = await mesh.owner.lanes.outboxDiagnostics()
        #expect(outboxes.allSatisfy { $0.peakPendingFrames <= HydrangeaNodeLanes.outboxWindow })

        await fast.client.disconnect()
        await slow.client.disconnect()
        await mesh.cleanup()
        let zero = await Self.soakPoll { budget.snapshot().processCharged == 0 ? [true] : [] }
        #expect(zero.first == true, Self.peaks(budget))
    }

    @Test func aFollowerWhoseConnectionDiesMidSoakLeavesNoBudgetBehind() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.owner.cleanup() }
        let budget = mesh.budget
        let slow = await mesh.connect("slow-mac")
        await slow.follower.follow(Self.root, role: .follower)
        await slow.follower.follow(Self.session, role: .standby)
        await Self.settle()
        slow.channel.setThrottled(true)

        // The link stalls with the lanes producing: bytes sit on the device's account.
        for round in 0..<12 {
            try mesh.owner.write("capture-\(round).bin", in: mesh.owner.rootPath, Self.blob(round, bytes: 512 * 1024))
            try mesh.owner.write("note-\(round).bin", in: mesh.owner.sessionPath, Self.blob(500 + round, bytes: 256 * 1024))
            await mesh.owner.scan()
            await Self.settle()
        }
        let held = await Self.queueDiagnostics(mesh)
        #expect(held.laneOutboxesParked >= 1, Self.peaks(budget))
        #expect(budget.snapshot().peer("slow-mac")?.charged ?? 0 > 0, Self.peaks(budget))

        // The connection dies. The host closes the link (its backlog releases what it held), the
        // sink says so to the lane service, and the outboxes' reservations go back.
        await slow.handler.close()
        var released = false
        for _ in 0..<200 {
            await Self.settle()
            mesh.owner.clock.advance(by: .seconds(1))
            await mesh.owner.lanes.tick()
            let accounts = budget.snapshot()
            let queue = await Self.queueDiagnostics(mesh)
            if accounts.processCharged == 0, accounts.waiters == 0, queue.laneOutboxReservedBytes == 0 {
                released = true
                break
            }
        }
        #expect(released, Self.peaks(budget))
        let final = budget.snapshot()
        #expect(final.forcedGrowths == 0, Self.peaks(budget))
        #expect(final.processPeakCharged <= budget.processLimit, Self.peaks(budget))
        #expect((final.peer("slow-mac")?.peakCharged ?? 0) <= budget.peerLimit, Self.peaks(budget))
        #expect(slow.channel.isClosed)

        await slow.client.disconnect()
        await mesh.cleanup()
    }
}
