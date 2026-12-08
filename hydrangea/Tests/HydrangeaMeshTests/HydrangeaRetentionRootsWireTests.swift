import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import HydrangeaMesh

/// The wire half of the retention roots stream (owner decision 2026-10-31): a host bounds every
/// head it serves, the `org.hydrangea.retention.roots` view pages the rest, and `PeerClient`
/// completes a bounded head from it, validated against the digest. The channel's payloads are
/// pinned byte for byte in `hydrangea/fixtures/retention-roots/v1/`; regenerate after an
/// intentional change from the `hydrangea/` package root:
///
///     HYDRANGEA_UPDATE_RETENTION_ROOTS_FIXTURES=1 swift test --filter HydrangeaRetentionRootsWireTests
@Suite("Hydrangea retention roots wire", .serialized)
struct HydrangeaRetentionRootsWireTests {
    private static let project = UUID(uuidString: "7C8D9E0F-1A2B-4345-8678-9ABCDEF01234")!
    private static let key = HydrangeaStreamKey(
        projectUUID: project, stream: .worktreeSnapshot, sessionID: "s1")

    private static func hex(_ value: Int, salt: String) -> String {
        HydrangeaCrypto.blobID(Data("\(salt)-\(value)".utf8))
    }

    private static func roots(_ count: Int) -> [HydrangeaRetainedRestoreRoot] {
        (0..<count).map { index in
            HydrangeaRetainedRestoreRoot(
                manifestID: hex(index, salt: "wire-root"), ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1),
                successorCheckpointManifestID: hex(index + 1, salt: "wire-root"))
        }
    }

    private static func head(roots: [HydrangeaRetainedRestoreRoot]) -> HydrangeaHead {
        HydrangeaHead(
            key: key, manifestID: hex(roots.count, salt: "wire-root"), ownerGeneration: 1,
            snapshotSeq: UInt64(roots.count + 1),
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
    }

    // MARK: Capability and log line

    // MARK: Host bounding

    // MARK: The roots view through PeerClient

    @Test func peerClientCompletesABoundedHeadThroughTheRootsView() async throws {
        let roots = Self.roots(3_000)
        let full = Self.head(roots: roots)
        let bridge = RootsBridge(heads: [full])
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let observed = HeadBox()
        await mesh.client.setHydrangeaHeadObserver { head, _ in observed.append(head) }

        // The reply carries the bounded head (the cache is cold) and never waits on the view…
        let reply = try #require(
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID))
        let served = try #require(reply.heads.first)
        #expect(HydrangeaRetentionRoots.isPartial(served))
        #expect(served.retention?.retainedRestoreRoots.count == 64)
        #expect(served.retention?.retainedRestoreRootCount == 3_000)
        #expect(served.retention?.retainedRestoreRootsDigest == HydrangeaRetentionRoots.digest(roots))
        // …while the page-in completes it, in order, and hands the full head to the observer.
        let delivered = await poll(timeout: .seconds(10)) { observed.heads }
        #expect(delivered == [full])
        #expect(await mesh.client.retainedRootsCache[HydrangeaStoredHeadKey(head: full)] == roots)

        // The next fetch completes from the cache with no view at all.
        let opens = await bridge.viewOpens
        let again = try #require(
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID))
        #expect(again.heads == [full])
        #expect(await bridge.viewOpens == opens)

        // A newer checkpoint pushed within the tail completes from the cache too.
        let next = Self.head(roots: Self.roots(3_001))
        await bridge.setHeads([next])
        await bridge.push(.hydrangeaHeadAdvanced(next))
        let afterPush = await poll(timeout: .seconds(10)) {
            observed.heads.count >= 2 ? observed.heads : []
        }
        #expect(afterPush.last == next)
        #expect(await bridge.viewOpens == opens)
        await mesh.stop()
    }

    // MARK: Fixture corpus

    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/retention-roots/v1", isDirectory: true)

    private static var fixtureRoots: [HydrangeaRetainedRestoreRoot] {
        [
            HydrangeaRetainedRestoreRoot(
                manifestID: String(repeating: "a", count: 64), ownerGeneration: 1, snapshotSeq: 1,
                successorCheckpointManifestID: String(repeating: "b", count: 64)),
            HydrangeaRetainedRestoreRoot(
                manifestID: String(repeating: "b", count: 64), ownerGeneration: 1, snapshotSeq: 2,
                successorCheckpointManifestID: String(repeating: "c", count: 64)),
        ]
    }

    private static func fixtureVectors() throws -> [(String, Data)] {
        let fixtureKey = HydrangeaStreamKey(
            projectUUID: UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9")!,
            stream: .worktreeSnapshot, sessionID: "session-1")
        let digest = HydrangeaRetentionRoots.digest(fixtureRoots)
        return [
            ("channel-params", try ProtocolJSON.encode(HydrangeaRetentionRootsParams(
                key: fixtureKey, writerDeviceID: nil, manifestID: String(repeating: "d", count: 64)))),
            ("channel-params-have", try ProtocolJSON.encode(HydrangeaRetentionRootsParams(
                key: HydrangeaStreamKey(
                    projectUUID: fixtureKey.projectUUID, stream: .worktreeSnapshot),
                writerDeviceID: "writer-mac", manifestID: String(repeating: "d", count: 64),
                haveCount: 1, haveDigest: HydrangeaRetentionRoots.digest(fixtureRoots.prefix(1))))),
            ("frame-header", try ProtocolJSON.encode(
                HydrangeaRetentionRootsHeader(count: 66, digest: digest, start: 0, end: 2))),
            ("frame-page", try ProtocolJSON.encode(HydrangeaRetentionRootsPage(offset: 0))),
            ("page-blob", try HydrangeaRetentionRoots.encodePage(fixtureRoots[...])),
            ("head-retention-bounded", try ProtocolJSON.encode(HydrangeaHeadRetention(
                retainedRestoreRoots: fixtureRoots, retainedRestoreRootCount: 66,
                retainedRestoreRootsDigest: digest))),
        ]
    }

    @Test func theChannelPayloadsMatchTheirFixturesByteForByte() throws {
        let vectors = try Self.fixtureVectors()
        let directory = Self.fixtureDirectory
        if ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_RETENTION_ROOTS_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, data) in vectors {
                try data.write(to: directory.appendingPathComponent("\(name).json"))
            }
        }
        for (name, data) in vectors {
            let expected = try Data(contentsOf: directory.appendingPathComponent("\(name).json"))
            #expect(data == expected, "fixture drift for \(name)")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(files == (vectors.map { "\($0.0).json" } + ["README.md"]).sorted())

        // Each payload decodes back, and survives a live-view body round trip over CBOR.
        let header = try ProtocolJSON.decode(
            HydrangeaRetentionRootsHeader.self,
            from: Data(contentsOf: directory.appendingPathComponent("frame-header.json")))
        let body = try JSONValue(parsing: ProtocolJSON.encode(header))
        let overCBOR = try CBORDecoder().decode(JSONValue.self, from: CBOREncoder().encode(body))
        #expect(try overCBOR.decoded(as: HydrangeaRetentionRootsHeader.self) == header)
        #expect(
            try HydrangeaRetentionRoots.decodePage(
                Data(contentsOf: directory.appendingPathComponent("page-blob.json")))
                == Self.fixtureRoots)
        let params = try ProtocolJSON.decode(
            HydrangeaRetentionRootsParams.self,
            from: Data(contentsOf: directory.appendingPathComponent("channel-params-have.json")))
        #expect(params.haveCount == 1)
        #expect(params.writerDeviceID == "writer-mac")
    }

    // MARK: Review follow-ups

    // MARK: Final review follow-ups

    /// F8: a roots view whose header does not describe the head settles nil at once, and the view
    /// is closed so the host stops serving it.
    @Test func aHeaderThatDisagreesWithTheHeadSettlesNilAndClosesTheView() async throws {
        let roots = Self.roots(1_000)
        let full = Self.head(roots: roots)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        let digest = HydrangeaRetentionRoots.digest(roots)
        let wrong: [HydrangeaRetentionRootsHeader] = [
            HydrangeaRetentionRootsHeader(count: 1_001, digest: digest, start: 0, end: 937),
            HydrangeaRetentionRootsHeader(
                count: 1_000, digest: String(repeating: "0", count: 64), start: 0, end: 936),
            HydrangeaRetentionRootsHeader(count: 1_000, digest: digest, start: 0, end: 1_000),
            HydrangeaRetentionRootsHeader(count: 1_000, digest: digest, start: 10, end: 936),
        ]
        for header in wrong {
            let bridge = RootsBridge(heads: [full], viewBehavior: .header(header))
            let mesh = try await Self.connectPeerClient(bridge: bridge)
            let outcome = FetchOutcome()
            let authority = mesh.authorityID
            let client = mesh.client
            Task {
                outcome.settle(await client.fetchHydrangeaRetainedRoots(for: partial, from: authority))
            }
            // Well inside the 60 s idle deadline a client that trusted the header would wait out.
            let settled = await poll(timeout: .seconds(5)) { outcome.settled }
            #expect(settled.count == 1, "\(header)")
            #expect(settled.first.flatMap { $0 } == nil)
            let cancelled = await poll { await bridge.viewCancels > 0 ? [true] : [] }
            #expect(cancelled == [true], "\(header)")
            await mesh.stop()
        }
    }

    // MARK: Harness

    private struct ConnectedPeer {
        let client: PeerClient
        let authorityID: String
        let host: SyncHost
        let listener: RootsListener

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

    /// A real `PeerClient` (which advertises `canPageHydrangeaRetentionRoots` and receives live
    /// views) dialing a real `SyncHost` at control scope.
    private static func connectPeerClient(bridge: RootsBridge) async throws -> ConnectedPeer {
        let authorityIdentity = DeviceIdentity()
        let authorityStore = InMemoryPairedDeviceStore()
        let listener = RootsListener()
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
            relayMembershipToken: "roots-token"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "roots-token", to: listener.inner)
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

private final class HeadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HydrangeaHead] = []
    func append(_ head: HydrangeaHead) { lock.withLock { storage.append(head) } }
    var heads: [HydrangeaHead] { lock.withLock { storage } }
}

/// Hands the host every dialed connection, remembering them so a test can drop one.
private final class RootsListener: SyncListener, @unchecked Sendable {
    let inner = ManualListener()
    private let lock = NSLock()
    private var accepted: [any FrameChannel] = []

    var channels: [any FrameChannel] { lock.withLock { accepted } }

    func start() throws -> AsyncStream<any FrameChannel> {
        let upstream = try inner.start()
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                for await connection in upstream {
                    self?.lock.withLock { self?.accepted.append(connection) }
                    continuation.yield(connection)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stop() { inner.stop() }
}

/// What a `RootsBridge` serves when a roots view opens.
private enum RootsViewBehavior: Sendable {
    /// The node's real producer.
    case real
    /// Sends this header as the only frame, then waits to be cancelled.
    case header(HydrangeaRetentionRootsHeader)
    /// Sends nothing and waits to be cancelled.
    case silent
}

/// The node's real roots producer, telling a test when the host is told the view is gone.
private final class CancelSpyProducer: SyncLiveViewProducer, @unchecked Sendable {
    private let inner: HydrangeaRetentionRootsProducer
    private let onCancel: @Sendable () -> Void

    init(inner: HydrangeaRetentionRootsProducer, onCancel: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onCancel = onCancel
    }

    func resync() async { await inner.resync() }
    func cancel() async {
        onCancel()
        await inner.cancel()
    }
}

/// A producer that emits at most one scripted header frame, so a test controls exactly what the
/// client sees, and records the cancellation a client's close brings.
private final class ScriptedRootsProducer: SyncLiveViewProducer, @unchecked Sendable {
    private let sink: SyncLiveViewSink
    private let header: HydrangeaRetentionRootsHeader?
    private let onCancel: @Sendable () -> Void

    init(
        sink: SyncLiveViewSink, header: HydrangeaRetentionRootsHeader?,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.sink = sink
        self.header = header
        self.onCancel = onCancel
        emit()
    }

    private func emit() {
        guard let header, let body = try? JSONValue(parsing: ProtocolJSON.encode(header)) else {
            return
        }
        sink.emit(epoch: "scripted", mode: .replace, body: body)
    }

    func resync() async { emit() }
    func cancel() async { onCancel() }
}

/// The result of a fetch run in a task, readable without awaiting it.
private final class FetchOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[HydrangeaRetainedRestoreRoot]?] = []
    func settle(_ value: [HydrangeaRetainedRestoreRoot]?) { lock.withLock { storage.append(value) } }
    var settled: [[HydrangeaRetainedRestoreRoot]?] { lock.withLock { storage } }
}

/// A holder serving fixed heads and the retention roots view, as the node does: the view pages
/// from `viewHeads` (the heads by default; a test swaps them to make the view disagree).
private actor RootsBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "roots-holder", hostName: "Roots Holder")
    let capabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true,
        canServeLiveViews: true)
    let modelCatalog = WireModelCatalog.empty

    private var heads: [HydrangeaHead]
    private let viewHeads: [HydrangeaHead]?
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?
    private var viewsGated: Bool
    private var viewWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var viewOpens = 0
    /// How many opened views the host was told are gone (the client closed them, or they ended).
    private(set) var viewCancels = 0
    private(set) var lastParams: HydrangeaRetentionRootsParams?
    private let viewBehavior: RootsViewBehavior

    init(
        heads: [HydrangeaHead], viewHeads: [HydrangeaHead]? = nil, gateViews: Bool = false,
        viewBehavior: RootsViewBehavior = .real
    ) {
        self.heads = heads
        self.viewHeads = viewHeads
        self.viewsGated = gateViews
        self.viewBehavior = viewBehavior
    }

    private func noteCancel() { viewCancels += 1 }

    func setHeads(_ heads: [HydrangeaHead]) { self.heads = heads }

    private func headsForView(_ projectUUID: UUID) async -> [HydrangeaHead] {
        if viewsGated { await withCheckedContinuation { viewWaiters.append($0) } }
        return (viewHeads ?? heads).filter { $0.key.projectUUID == projectUUID }
    }

    private func noteOpen(_ request: SyncLiveViewRequest) {
        viewOpens += 1
        lastParams = try? request.params.decoded(as: HydrangeaRetentionRootsParams.self)
    }

    func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard request.namespace == HydrangeaRetentionRootsChannel.namespace else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        noteOpen(request)
        let onCancel: @Sendable () -> Void = { [weak self] in
            Task { await self?.noteCancel() }
        }
        switch viewBehavior {
        case .real:
            let real = try await HydrangeaRetentionRootsProducer.open(request, sink: sink) {
                [weak self] projectUUID in
                await self?.headsForView(projectUUID) ?? []
            }
            return CancelSpyProducer(inner: real, onCancel: onCancel)
        case .header(let header):
            return ScriptedRootsProducer(sink: sink, header: header, onCancel: onCancel)
        case .silent:
            return ScriptedRootsProducer(sink: sink, header: nil, onCancel: onCancel)
        }
    }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        guard let projectUUID else { return heads }
        return heads.filter { $0.key.projectUUID == projectUUID }
    }

    func hydrangeaAppliedProjectPins(projectUUID: UUID?) async -> [HydrangeaAppliedProjectPin] {
        []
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
