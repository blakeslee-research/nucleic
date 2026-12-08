import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import HydrangeaMesh

/// Canary 1025's mesh churn: a `hydrangeaHeads` reply of every head of every project went out as
/// one 17.56 MB frame, over every receiver's 16 MiB cap, so each inbound link reset seconds after
/// its welcome. A paging client now gets the snapshot in pages under 1 MiB, applied only after the
/// last; any other client gets an empty reply instead of a frame it would die on; head-advance
/// pushes to a link that is behind coalesce to the newest head per key (a same-position conflict
/// excepted); and a cast catch-up batch over the cap is bisected rather than dropped.
@Suite("Hydrangea heads paging", .serialized)
struct HydrangeaHeadsPagingTests {
    private static let projects = [
        UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9")!,
        UUID(uuidString: "1A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9")!,
    ]
    private static let mebibyte = 1024 * 1024

    /// `count` heads across two projects, each carrying a manifest id of about `idBytes` bytes,
    /// so a test can reach a given snapshot size with few heads.
    static func heads(count: Int, idBytes: Int) -> [HydrangeaHead] {
        let padding = String(repeating: "a", count: idBytes)
        return (0..<count).map { index in
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: projects[index % projects.count], stream: .history,
                    sessionID: "session-\(index)"),
                manifestID: "\(index)-\(padding)", ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1))
        }
    }

    private static func pin(_ index: Int) -> HydrangeaAppliedProjectPin {
        HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: "local-\(index)"), sourceProjectUUID: projects[0],
            writerDeviceID: "landing", historyManifestID: "history-\(index)",
            rootCheckoutManifestID: "root-\(index)")
    }

    /// The bytes a page puts on the wire inside its length prefix: the sealed `HostMsg`.
    private static func sealedSize(_ reply: HydrangeaHeadsReply) throws -> Int {
        try CBOREncoder().encode(HostMsg.hydrangeaHeads(reply)).count + 16
    }

    // MARK: Page cutting

    @Test func pagesStayUnderOneMiBInOrderWithThePinsLast() throws {
        let heads = Self.heads(count: 3_000, idBytes: 1_000)
        let reply = HydrangeaHeadsReply(
            requestID: "r", heads: heads, appliedProjectPins: [Self.pin(0), Self.pin(1)])
        #expect(try Self.sealedSize(reply) > 2 * Self.mebibyte)

        let pages = ConnectionHandler.hydrangeaHeadsPages(
            reply, budget: ConnectionHandler.hydrangeaHeadsPageBudget, wireDialect: .v1)

        #expect(pages.count > 2)
        for (index, page) in pages.enumerated() {
            #expect(try Self.sealedSize(page) < Self.mebibyte)
            #expect(page.requestID == "r")
            #expect(page.pageIndex == index)
            #expect(page.pageCount == pages.count)
            #expect(page.isLastPage == (index == pages.count - 1))
            #expect(page.appliedProjectPins == (page.isLastPage ? reply.appliedProjectPins : []))
        }
        #expect(pages.flatMap(\.heads) == heads)
    }

    // MARK: Client reassembly

    @Test func aPageOutOfOrderOrWithAnotherCountInvalidatesTheFetch() {
        let heads = Self.heads(count: 2, idBytes: 4)
        var skipped = HydrangeaHeadsAssembly()
        let skippedOutcome = skipped.add(HydrangeaHeadsReply(
            requestID: "r", heads: heads, pageIndex: 1, pageCount: 3))
        var recounted = HydrangeaHeadsAssembly()
        let firstOutcome = recounted.add(HydrangeaHeadsReply(
            requestID: "r", heads: heads, pageIndex: 0, pageCount: 3))
        let recountedOutcome = recounted.add(HydrangeaHeadsReply(
            requestID: "r", heads: heads, pageIndex: 1, pageCount: 4))
        #expect(skippedOutcome == .invalid)
        #expect(firstOutcome == .incomplete)
        #expect(recountedOutcome == .invalid)
    }

    // MARK: Host and client over a fake connection

    /// A paged reply past the assembly bounds settles nil, logged once per peer.
    @Test func aReplyPastTheAssemblyBoundsSettlesNilAndLogsOnce() async throws {
        var tooManyPages = HydrangeaHeadsAssembly()
        #expect(tooManyPages.add(HydrangeaHeadsReply(
            requestID: "r", heads: [], pageIndex: 0,
            pageCount: HydrangeaHeadsAssembly.maxPages + 1)) == .overBound)
        var tooManyBytes = HydrangeaHeadsAssembly()
        let half = HydrangeaHeadsAssembly.maxBytes / 2
        #expect(tooManyBytes.add(
            HydrangeaHeadsReply(requestID: "r", heads: [], pageIndex: 0, pageCount: 3),
            size: half) == .incomplete)
        #expect(tooManyBytes.add(
            HydrangeaHeadsReply(requestID: "r", heads: [], pageIndex: 1, pageCount: 3),
            size: half) == .incomplete)
        #expect(tooManyBytes.add(
            HydrangeaHeadsReply(requestID: "r", heads: [], pageIndex: 2, pageCount: 3),
            size: 1) == .overBound)

        let bridge = PagingBridge(heads: [], gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let log = LineBox()
        await mesh.client.setLifecycleLog { log.append($0) }
        var seen: Set<String> = []
        for _ in 0..<2 {
            let fetch = Task {
                await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
            }
            let known = seen
            let id = try #require(await poll {
                await mesh.client.hydrangeaHeadFetchRequestIDs.filter { !known.contains($0) }
            }.first)
            seen.insert(id)
            await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
                requestID: id, heads: [], pageIndex: 0,
                pageCount: HydrangeaHeadsAssembly.maxPages + 1))
            #expect(await fetch.value == nil)
        }
        #expect(log.lines.filter { $0.contains("past the assembly bounds") }.count == 1)
        await bridge.release()
        await mesh.stop()
    }

    // MARK: Head-advance fan-out

    // MARK: Cast catch-up over the cap

    // MARK: Review follow-ups

    /// A snapshot spanning more pages or bytes than the client assembles is refused before any
    /// page goes out (the client would drop it), logged once for the connection, and streams
    /// normally once it is within the bound.
    @Test func theHostStopsAtThePageBound() async throws {
        let heads = Self.heads(count: 3_000, idBytes: 1_000)  // about 3 MB, three-plus pages
        let raw = try await Self.pairRaw(bridge: PagingBridge(heads: heads), caps: Self.pagingCaps)

        await raw.handler.setHydrangeaHeadsBound(pages: 2, bytes: .max)
        for id in ["over-1", "over-2", "over-3"] {
            await raw.client.send(.fetchHydrangeaHeads(
                HydrangeaHeadsFetch(requestID: id, projectUUID: nil)))
            let refusals = await poll { await raw.log.events.compactMap(Self.refusal(of: id)) }
            #expect(refusals.count == 1)
            #expect(refusals.first?.id == nil)
        }
        await raw.handler.setHydrangeaHeadsBound(pages: .max, bytes: 2 * Self.mebibyte)
        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "over-bytes", projectUUID: nil)))
        _ = await poll { await raw.log.events.compactMap(Self.refusal(of: "over-bytes")) }

        let events = await raw.log.events
        for id in ["over-1", "over-2", "over-3", "over-bytes"] {
            #expect(events.compactMap(Self.headsReply(of: id)).isEmpty)
        }
        #expect(await raw.handler.hydrangeaHeadsPagingRequestIDs.isEmpty)
        #expect(await raw.handler.headsOverBoundLogCount == 1)
        #expect(try #require(await raw.handler.lastHeadsOverBoundLine).contains("past the paging bound"))

        await raw.handler.setHydrangeaHeadsBound(
            pages: HydrangeaHeadsAssembly.maxPages, bytes: HydrangeaHeadsAssembly.maxBytes)
        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "within", projectUUID: nil)))
        let pages = await poll(timeout: .seconds(10)) {
            let all = await raw.log.events.compactMap(Self.headsReply(of: "within"))
            return all.last?.isLastPage == true ? all : []
        }
        #expect(pages.flatMap(\.heads) == heads)
        #expect(await raw.handler.headsOverBoundLogCount == 1)
        await raw.stop()
    }

    // MARK: Harness

    private static let pagingCaps = WireClientCapabilities(
        canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true, canPageHydrangeaHeads: true)

    private static func headsReply(
        of requestID: String
    ) -> @Sendable (SyncClient.Event) -> HydrangeaHeadsReply? {
        { event in
            guard case .hydrangeaHeads(let reply) = event, reply.requestID == requestID
            else { return nil }
            return reply
        }
    }

    private static func refusal(
        of requestID: String
    ) -> @Sendable (SyncClient.Event) -> HydrangeaBlobUnavailable? {
        { event in
            guard case .hydrangeaManifestUnavailable(let un) = event, un.requestID == requestID
            else { return nil }
            return un
        }
    }

    private static let castCatchUp: @Sendable (SyncClient.Event) -> CastCatchUp? = { event in
        guard case .castCatchUp(let batch) = event else { return nil }
        return batch
    }

    private static let castOrigin = "cast-origin"

    private static func cast(_ seq: UInt64, bytes: Int) -> WireCast {
        WireCast(
            originHostID: castOrigin, channel: "activity", castSeq: seq, mode: .stream,
            typeID: "test", payload: Data(repeating: 0x61, count: bytes),
            sentAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)))
    }

    /// A raw `SyncClient` paired to a hand-built `ConnectionHandler`, so a test can read the
    /// handler's state, with every event the client saw logged in order.
    private struct Raw: Sendable {
        let host: SyncHost
        let client: SyncClient
        let log: EventLog
        let channel: StallableChannel
        let handler: ConnectionHandler

        func stop() async {
            await client.disconnect()
            await handler.close()
            await host.stop()
        }
    }

    private static func pairRaw(
        bridge: any SyncHostBridge, caps: WireClientCapabilities,
        bulkHighWater: Int = SyncHost.defaultBulkBacklogHighWater, countsSends: Bool = false
    ) async throws -> Raw {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        // A listener that accepts nothing subscribes the host to the bridge's broadcasts, which
        // the hand-built handler receives through `register`.
        try await host.start(listener: ManualListener())
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let server = StallableChannel(serverCh, countsSends: countsSends)
        let handler = ConnectionHandler(
            connection: server, bridge: bridge, identity: identity, store: store, host: host,
            bulkHighWater: bulkHighWater)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac", clientCaps: caps)
        let log = EventLog()
        await log.consume(client.start())
        _ = await poll(timeout: .seconds(10)) {
            await log.events.filter { if case .ready = $0 { true } else { false } }
        }
        return Raw(host: host, client: client, log: log, channel: server, handler: handler)
    }

    private struct ConnectedPeer {
        let client: PeerClient
        let authorityID: String
        let host: SyncHost
        let listener: StallingListener

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

    /// A real `PeerClient` dialing a real `SyncHost` whose accepted channels count what they send
    /// as backlog and never drain it (`bulkHighWater` decides when the host's bulk pauses).
    private static func connectPeerClient(
        bridge: PagingBridge, bulkHighWater: Int = SyncHost.defaultBulkBacklogHighWater
    ) async throws -> ConnectedPeer {
        let authorityIdentity = DeviceIdentity()
        let authorityStore = InMemoryPairedDeviceStore()
        let listener = StallingListener(countsSends: bulkHighWater != SyncHost.defaultBulkBacklogHighWater)
        let host = SyncHost(
            identity: authorityIdentity, bridge: bridge, store: authorityStore,
            dedupGrace: .milliseconds(50), bulkBacklogHighWater: bulkHighWater)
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
            relayMembershipToken: "paging-token"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "paging-token", to: listener.inner)
        let client = PeerClient(
            identity: landingIdentity, store: landingStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: landingIdentity.hostID, deviceLabel: "Landing Mac",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        let connected = await poll { (await client.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == authorityIdentity.hostID)
        return ConnectedPeer(
            client: client, authorityID: authorityIdentity.hostID, host: host, listener: listener)
    }
}

/// The host end of a pipe whose write backlog the test controls. With `countsSends`, every frame
/// adds to it and nothing drains it, as a transport stuck on a slow reader would.
private final class StallableChannel: FrameChannel, @unchecked Sendable {
    private let inner: any FrameChannel
    private let countsSends: Bool
    private let lock = NSLock()
    private var backlog = 0
    private var sent = 0
    private var sentFrameCount = 0
    private var largest = 0

    init(_ inner: any FrameChannel, countsSends: Bool = false) {
        self.inner = inner
        self.countsSends = countsSends
    }

    var peerDescription: String { inner.peerDescription }
    var transport: SyncTransportHint? { .lan }
    var outboundBacklogBytes: Int? { lock.withLock { backlog } }
    var sentBytes: Int { lock.withLock { sent } }
    var framesSent: Int { lock.withLock { sentFrameCount } }
    /// The largest frame payload handed to the transport.
    var largestFrame: Int { lock.withLock { largest } }
    func setBacklog(_ bytes: Int) { lock.withLock { backlog = bytes } }
    /// The transport writes out everything queued.
    func drain() { setBacklog(0) }

    func frames() -> AsyncStream<Data> { inner.frames() }
    func send(_ frame: Data) {
        lock.withLock {
            sent += frame.count
            sentFrameCount += 1
            largest = max(largest, frame.count)
            if countsSends { backlog += frame.count }
        }
        inner.send(frame)
    }
    func close() { inner.close() }
}

/// Every event a `SyncClient` emitted, in arrival order (tests poll it instead of waiting on
/// one event, so a frame that never comes fails the poll rather than hanging the test).
private actor EventLog {
    private(set) var events: [SyncClient.Event] = []

    func consume(_ stream: AsyncStream<SyncClient.Event>) {
        Task { [weak self] in
            for await event in stream { await self?.append(event) }
        }
    }

    private func append(_ event: SyncClient.Event) { events.append(event) }
}

private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}

/// Hands the host every dialed connection wrapped in a `StallableChannel`.
private final class StallingListener: SyncListener, @unchecked Sendable {
    let inner = ManualListener()
    private let countsSends: Bool
    private let lock = NSLock()
    private var accepted: [StallableChannel] = []

    init(countsSends: Bool) { self.countsSends = countsSends }

    var channels: [StallableChannel] { lock.withLock { accepted } }

    func start() throws -> AsyncStream<any FrameChannel> {
        let upstream = try inner.start()
        let countsSends = countsSends
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                for await connection in upstream {
                    let wrapped = StallableChannel(connection, countsSends: countsSends)
                    self?.lock.withLock { self?.accepted.append(wrapped) }
                    continuation.yield(wrapped)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stop() { inner.stop() }
}

/// A Hydrangea holder serving a fixed head snapshot, with a live broadcast leg.
private actor PagingBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "paging-holder", hostName: "Paging Holder")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)
    let modelCatalog = WireModelCatalog.empty

    private let heads: [HydrangeaHead]
    private let appliedPins: [HydrangeaAppliedProjectPin]
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?
    /// While set, a heads request waits until `release()`: a host that has not answered yet.
    private var gated: Bool
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        heads: [HydrangeaHead], appliedPins: [HydrangeaAppliedProjectPin] = [],
        gated: Bool = false
    ) {
        self.heads = heads
        self.appliedPins = appliedPins
        self.gated = gated
    }

    func release() {
        gated = false
        let waiters = gateWaiters
        gateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// How many heads requests reached the host.
    private(set) var headsRequests = 0

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        headsRequests += 1
        if gated { await withCheckedContinuation { gateWaiters.append($0) } }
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

// MARK: - Per-project digest, budgeted head flush, connect push cap (scout 1026 P1, P2)

/// Build 1026: every reconnect re-sent ~18 MB of heads that had not moved, a head-advance flush
/// queued up to 11.7 MB at once, and the first 40 s of one connection queued about 40 MB. A
/// digesting client now gets only the projects whose digest moved; the head flush stops at a byte
/// budget per tick; and what a connection sends unsolicited at connect is capped.
extension HydrangeaHeadsPagingTests {
    private static let digestProjects = (0..<4).map {
        UUID(uuidString: "D1000000-0000-4000-8000-00000000000\($0)")!
    }

    private static let digestCaps = WireClientCapabilities(
        canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true, canPageHydrangeaHeads: true,
        canDigestHydrangeaHeads: true)

    private static func digestHeads(
        projects: Int, perProject: Int, idBytes: Int
    ) -> [HydrangeaHead] {
        let padding = String(repeating: "h", count: idBytes)
        return (0..<projects).flatMap { project in
            (0..<perProject).map { index in
                HydrangeaHead(
                    key: HydrangeaStreamKey(
                        projectUUID: digestProjects[project], stream: .history,
                        sessionID: "p\(project)-s\(index)"),
                    manifestID: "p\(project)-\(index)-\(padding)", ownerGeneration: 1,
                    snapshotSeq: UInt64(index + 1))
            }
        }
    }

    private static func moved(_ head: HydrangeaHead, by seqs: UInt64) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: "\(head.manifestID)-moved\(seqs)",
            ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq + seqs)
    }

    private static func fetchWire(
        _ raw: Raw, _ requestID: String, digests: [UUID: String]
    ) async throws -> HydrangeaHeadsReply {
        await raw.client.send(.fetchHydrangeaHeads(HydrangeaHeadsFetch(
            requestID: requestID, projectUUID: nil,
            projectDigests: digests.map {
                HydrangeaProjectHeadsDigest(projectUUID: $0.key, digest: $0.value)
            })))
        return try #require(await poll(timeout: .seconds(10)) {
            await raw.log.events.compactMap(Self.headsReply(of: requestID))
        }.first)
    }

    /// The host's answer on the wire: the moved project is re-sent whole, the others are marked
    /// unchanged, a project gone from the holder is in neither list, and a client that did not
    /// advertise the capability gets every head whatever digests it sends.
    @Test func aChangedProjectIsResentAndTheOthersMarkedUnchanged() async throws {
        let heads = Self.digestHeads(projects: 3, perProject: 4, idBytes: 16)
        let bridge = DigestBridge(heads: heads)
        let raw = try await Self.pairRaw(bridge: bridge, caps: Self.digestCaps)
        let digests = HydrangeaHeadsDigest.digests(byProject: heads)
        let (p0, p1, p2) = (Self.digestProjects[0], Self.digestProjects[1], Self.digestProjects[2])

        let same = try await Self.fetchWire(raw, "same", digests: digests)
        #expect(same.heads.isEmpty)
        #expect(Set(same.unchangedProjects) == [p0, p1, p2])

        var next = heads
        next[4] = Self.moved(heads[4], by: 1)  // project 1's first head advances
        await bridge.setHeads(next)
        let one = try await Self.fetchWire(raw, "one", digests: digests)
        #expect(one.heads == next.filter { $0.key.projectUUID == p1 })
        #expect(one.unchangedProjects == [p0, p2].sorted { $0.uuidString < $1.uuidString })

        await bridge.setHeads(next.filter { $0.key.projectUUID != p2 })
        let gone = try await Self.fetchWire(raw, "gone", digests: digests)
        #expect(gone.heads == next.filter { $0.key.projectUUID == p1 })
        #expect(gone.unchangedProjects == [p0])
        await raw.stop()

        let legacy = try await Self.pairRaw(bridge: bridge, caps: Self.pagingCaps)
        let full = try await Self.fetchWire(legacy, "legacy", digests: digests)
        #expect(full.heads == next.filter { $0.key.projectUUID != p2 })
        #expect(full.unchangedProjects.isEmpty)
        await legacy.stop()
    }

    /// A project marked unchanged whose held heads moved after the fetch went out (a push landed
    /// meanwhile) fails the re-verify: it is fetched again, and the push still wins the fold.
    @Test func anUnchangedMarkWhoseDigestNoLongerMatchesIsRefetched() async throws {
        let heads = Self.digestHeads(projects: 2, perProject: 3, idBytes: 16)
        let bridge = DigestBridge(heads: heads)
        let mesh = try await Self.connectDigestPeer(bridge: bridge)
        _ = try #require(await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID))

        await bridge.setGated(true)
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        _ = try #require(await poll { await mesh.client.hydrangeaHeadFetchRequestIDs }.first)
        let pushed = Self.moved(heads[0], by: 10)
        await bridge.push(.hydrangeaHeadAdvanced(pushed))
        let landed = await poll {
            let held = await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] ?? []
            return held.contains(pushed) ? [true] : []
        }
        #expect(landed == [true])
        await bridge.release()

        let reply = try #require(await fetch.value)
        #expect(Set(reply.heads) == Set([pushed] + heads.dropFirst()))
        #expect(await mesh.client.hydrangeaHeadsRefetchedProjects == 1)
        #expect(await bridge.headsRequests == 3)  // the first, the digest fetch, the refetch
        await mesh.stop()
    }

    /// `connectPeerClient` for a `DigestBridge` holder.
    private static func connectDigestPeer(bridge: DigestBridge) async throws -> ConnectedPeer {
        let authorityIdentity = DeviceIdentity()
        let authorityStore = InMemoryPairedDeviceStore()
        let listener = StallingListener(countsSends: false)
        let host = SyncHost(
            identity: authorityIdentity, bridge: bridge, store: authorityStore,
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
            relayMembershipToken: "digest-token"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "digest-token", to: listener.inner)
        let client = PeerClient(
            identity: landingIdentity, store: landingStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: landingIdentity.hostID, deviceLabel: "Landing Mac",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        let connected = await poll { (await client.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == authorityIdentity.hostID)
        return ConnectedPeer(
            client: client, authorityID: authorityIdentity.hostID, host: host, listener: listener)
    }
}

/// A Hydrangea holder whose heads a test moves, gated on demand.
private actor DigestBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "digest-holder", hostName: "Digest Holder")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)
    let modelCatalog = WireModelCatalog.empty

    private var heads: [HydrangeaHead]
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?
    private var gated = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    /// How many heads requests reached the host.
    private(set) var headsRequests = 0

    init(heads: [HydrangeaHead]) { self.heads = heads }

    func setHeads(_ heads: [HydrangeaHead]) { self.heads = heads }
    func setGated(_ gated: Bool) { self.gated = gated }

    func release() {
        gated = false
        let waiters = gateWaiters
        gateWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        headsRequests += 1
        if gated { await withCheckedContinuation { gateWaiters.append($0) } }
        guard let projectUUID else { return heads }
        return heads.filter { $0.key.projectUUID == projectUUID }
    }

    func hydrangeaAppliedProjectPins(
        projectUUID: UUID?
    ) async -> [HydrangeaAppliedProjectPin] { [] }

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
