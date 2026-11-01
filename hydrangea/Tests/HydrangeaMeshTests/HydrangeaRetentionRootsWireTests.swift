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

    @Test func theRootsCapabilityIsAdvertisedAndEncodedOnlyWhenSet() throws {
        let off = String(decoding: try ProtocolJSON.encode(WireClientCapabilities()), as: UTF8.self)
        #expect(!off.contains("canPageHydrangeaRetentionRoots"))
        let on = WireClientCapabilities(canPageHydrangeaRetentionRoots: true)
        let encoded = try ProtocolJSON.encode(on)
        #expect(String(decoding: encoded, as: UTF8.self).contains("canPageHydrangeaRetentionRoots"))
        #expect(
            try ProtocolJSON.decode(WireClientCapabilities.self, from: encoded)
                .canPageHydrangeaRetentionRoots)
        #expect(
            try CBORDecoder().decode(
                WireClientCapabilities.self, from: CBOREncoder().encode(on))
                .canPageHydrangeaRetentionRoots)
        #expect(
            !(try ProtocolJSON.decode(WireClientCapabilities.self, fromString: #"{"mesh":1}"#))
                .canPageHydrangeaRetentionRoots)
    }

    @Test func theLargeFrameLineNamesTheHeadSizeAndRootCount() {
        let huge = Self.head(roots: Self.roots(5_000))
        let push = ConnectionHandler.headsFrameDetail(.hydrangeaHeadAdvanced(huge))
        #expect(push.hasPrefix(" head="))
        #expect(push.contains("roots=5000"))
        #expect(!push.contains("heads="))
        // A bounded head reports the full count it stands for, not its tail.
        let bounded = HydrangeaRetentionRoots.bounded(huge, stateSummary: true)
        #expect(
            ConnectionHandler.headsFrameDetail(.hydrangeaHeadAdvanced(bounded))
                .contains("roots=5000"))
        let small = HydrangeaHead(
            key: Self.key, manifestID: "m", ownerGeneration: 1, snapshotSeq: 1)
        let reply = ConnectionHandler.headsFrameDetail(
            .hydrangeaHeads(HydrangeaHeadsReply(requestID: "r", heads: [small, huge])))
        #expect(reply.contains("roots=5000"))
        #expect(reply.contains("heads=2 totalRoots=5000"))
        #expect(
            ConnectionHandler.headsFrameDetail(
                .error(WireError(code: .unsupported, message: "x"))).isEmpty)
    }

    // MARK: Host bounding

    @Test func aClientThatCannotPageGetsTheTailAndNoSummary() async throws {
        let full = Self.head(roots: Self.roots(3_000))
        let bridge = RootsBridge(heads: [full])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true,
                canPageHydrangeaHeads: true))

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "tail", projectUUID: nil)))
        let replies = await poll { await raw.log.events.compactMap(Self.headsReply("tail")) }
        let served = try #require(replies.first?.heads.first)
        #expect(served.retention?.retainedRestoreRoots == Array(Self.roots(3_000).suffix(64)))
        #expect(served.retention?.retainedRestoreRootCount == nil)
        #expect(served.retention?.retainedRestoreRootsDigest == nil)

        await bridge.push(.hydrangeaHeadAdvanced(full))
        let pushed = await poll { await raw.log.events.compactMap(Self.headAdvance) }
        #expect(pushed.first?.retention?.retainedRestoreRoots.count == 64)
        #expect(pushed.first?.retention?.retainedRestoreRootCount == nil)
        // The full head is ~690 KB of roots; nothing that large ever reached a frame.
        #expect(raw.channel.largestFrame < 128 * 1024)
        await raw.stop()
    }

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

    @Test func theRootsViewSkipsAPrefixTheClientProvesItHolds() async throws {
        let roots = Self.roots(2_000)
        let full = Self.head(roots: roots)
        let bridge = RootsBridge(heads: [full])
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)

        let fetched = await mesh.client.fetchHydrangeaRetainedRoots(
            for: partial, known: Array(roots[..<1_500]), from: mesh.authorityID)
        #expect(fetched == roots)
        let params = try #require(await bridge.lastParams)
        #expect(params.haveCount == 1_500)
        #expect(params.haveDigest == HydrangeaRetentionRoots.digest(roots[..<1_500]))
        #expect(params.manifestID == full.manifestID)
        await mesh.stop()
    }

    @Test func aDigestMismatchSettlesNil() async throws {
        let roots = Self.roots(1_000)
        let full = Self.head(roots: roots)
        // The view serves another list under the same head: its header and pages disagree with
        // the digest the head carried.
        var tampered = roots
        tampered[3] = Self.roots(2_000)[1_999]
        let bridge = RootsBridge(heads: [full], viewHeads: [Self.retarget(full, roots: tampered)])
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)

        #expect(
            await mesh.client.fetchHydrangeaRetainedRoots(for: partial, from: mesh.authorityID)
                == nil)
        await mesh.stop()
    }

    @Test func aHeadTheHostNoLongerHoldsSettlesNil() async throws {
        let full = Self.head(roots: Self.roots(1_000))
        let moved = Self.head(roots: Self.roots(1_001))
        let bridge = RootsBridge(heads: [moved])
        let mesh = try await Self.connectPeerClient(bridge: bridge)

        #expect(
            await mesh.client.fetchHydrangeaRetainedRoots(
                for: HydrangeaRetentionRoots.bounded(full, stateSummary: true),
                from: mesh.authorityID) == nil)
        // And a head that was never bounded asks for nothing.
        #expect(
            await mesh.client.fetchHydrangeaRetainedRoots(for: full, from: mesh.authorityID)
                == nil)
        #expect(await bridge.viewOpens == 1)
        await mesh.stop()
    }

    @Test func aDisconnectMidViewSettlesNil() async throws {
        let full = Self.head(roots: Self.roots(1_000))
        let bridge = RootsBridge(heads: [full], gateViews: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        let fetch = Task {
            await mesh.client.fetchHydrangeaRetainedRoots(for: partial, from: mesh.authorityID)
        }
        let opened = await poll { await bridge.viewOpens > 0 ? [true] : [] }
        #expect(opened == [true])
        mesh.listener.channels.last?.close()

        #expect(await fetch.value == nil)
        await bridge.releaseViews()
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

    /// Finding 3: the host hashes a head's full list once per (lane, manifest), not per reply and
    /// push per client, even when each reply reads a fresh copy of the list.
    @Test func theHostDigestsAHeadOncePerLaneAndManifest() throws {
        let cache = ConnectionHandler.RetentionDigestCache()
        let full = Self.head(roots: Self.roots(5_000))
        let first = HydrangeaRetentionRoots.bounded(
            full, stateSummary: true,
            digest: { cache.digest(of: $0, head: full) })
        let copy = try ProtocolJSON.decode(HydrangeaHead.self, from: ProtocolJSON.encode(full))
        let second = HydrangeaRetentionRoots.bounded(
            copy, stateSummary: true,
            digest: { cache.digest(of: $0, head: copy) })
        #expect(first == second)
        #expect(cache.misses == 1)
        #expect(first.retention?.retainedRestoreRootsDigest
            == HydrangeaRetentionRoots.digest(Self.roots(5_000)))
        // The next checkpoint is another manifest: hashed afresh.
        let next = Self.head(roots: Self.roots(5_001))
        _ = HydrangeaRetentionRoots.bounded(
            next, stateSummary: true, digest: { cache.digest(of: $0, head: next) })
        #expect(cache.misses == 2)
    }

    private static func bareClient() -> PeerClient {
        let identity = DeviceIdentity()
        return PeerClient(
            identity: identity, store: InMemoryPairedDeviceStore(), dialer: LoopbackPeerDialer(),
            config: PeerClient.Config(deviceID: identity.hostID, deviceLabel: "Bare Mac"))
    }

    /// Finding 7: the client keeps the full lists of at most `retainedRootsCacheLanes` lanes,
    /// least recently used out first.
    @Test func theRootsCacheKeepsTheMostRecentlyUsedLanes() async {
        let client = Self.bareClient()
        let lanes = (0..<10).map { index in
            HydrangeaStoredHeadKey(streamKey: HydrangeaStreamKey(
                projectUUID: Self.project, stream: .worktreeSnapshot, sessionID: "s\(index)"))
        }
        for lane in lanes { await client.rememberRetainedRoots(Self.roots(10), lane: lane) }
        // Touch lane 2 so it is the most recent before two more arrive.
        await client.rememberRetainedRoots(Self.roots(10), lane: lanes[2])
        let cached = Set(await client.retainedRootsCache.keys)
        #expect(cached.count == PeerClient.retainedRootsCacheLanes)
        #expect(cached == Set(lanes[2...]))
    }

    /// Finding 7: a peer's received heads go once the peer is no longer paired.
    @Test func anUnpairedPeersReceivedHeadsAreDropped() async throws {
        let client = Self.bareClient()
        await client.setHydrangeaHeadsReceived([Self.head(roots: Self.roots(2))], for: "ghost")
        #expect(await client.hydrangeaHeadsReceived["ghost"] == nil)

        let bridge = RootsBridge(heads: [])
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let kept = [Self.head(roots: Self.roots(2))]
        await mesh.client.setHydrangeaHeadsReceived(kept, for: mesh.authorityID)
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == kept)
        await mesh.client.setHydrangeaHeadsReceived(kept, for: "ghost")
        #expect(await mesh.client.hydrangeaHeadsReceived["ghost"] == nil)
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == kept)
        await mesh.stop()
    }

    /// Finding 12: an older head whose page-in finishes after a newer head of its lane arrived is
    /// never handed to the observer, and never replaces the newer list.
    @Test func anOlderPageInThatFinishesLateIsDropped() async throws {
        let older = Self.head(roots: Self.roots(1_000))
        let newer = Self.head(roots: Self.roots(1_001))
        let bridge = RootsBridge(heads: [newer], viewHeads: [older, newer], gateViews: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let observed = HeadBox()
        await mesh.client.setHydrangeaHeadObserver { head, _ in observed.append(head) }

        let olderPageIn = await mesh.client.startRetainedRootsPageIn(
            HydrangeaRetentionRoots.bounded(older, stateSummary: true), from: mesh.authorityID,
            deliverPartialOnFailure: false)
        _ = await poll { await bridge.viewOpens >= 1 ? [true] : [] }
        await mesh.client.completingPushedRetention(
            HydrangeaRetentionRoots.bounded(newer, stateSummary: true), from: mesh.authorityID)
        _ = await poll { await bridge.viewOpens >= 2 ? [true] : [] }
        await bridge.releaseViews()

        #expect(await olderPageIn.value == nil)
        let delivered = await poll(timeout: .seconds(10)) { observed.heads }
        #expect(delivered == [newer])
        #expect(
            await mesh.client.retainedRootsCache[HydrangeaStoredHeadKey(head: newer)]
                == Self.roots(1_001))
        await mesh.stop()
    }

    // MARK: Final review follow-ups

    /// F2: the coordinator's own request for a head's roots shares the page-in a heads reply
    /// already started, rather than paging the same list again, and what it fetches fills the
    /// cache that answers the next request.
    @Test func twoConcurrentRootsRequestsForOneHeadShareOneView() async throws {
        let roots = Self.roots(3_000)
        let full = Self.head(roots: roots)
        let bridge = RootsBridge(heads: [full], gateViews: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        let observed = HeadBox()
        await mesh.client.setHydrangeaHeadObserver { head, _ in observed.append(head) }
        let authority = mesh.authorityID

        // A heads reply starts the page-in; the coordinator then asks for the same roots with a
        // list of its own, and so does a second caller.
        let reply = HydrangeaHeadsReply(requestID: "r", heads: [partial])
        _ = await mesh.client.completingRetention(reply, from: authority)
        let coordinator = Task {
            await mesh.client.fetchHydrangeaRetainedRoots(
                for: partial, known: Array(roots[..<500]), from: authority)
        }
        let second = Task {
            await mesh.client.fetchHydrangeaRetainedRoots(for: partial, from: authority)
        }
        let opened = await poll { await bridge.viewOpens > 0 ? [true] : [] }
        #expect(opened == [true])
        try? await Task.sleep(for: .milliseconds(200))
        await bridge.releaseViews()

        #expect(await coordinator.value == roots)
        #expect(await second.value == roots)
        #expect(await bridge.viewOpens == 1)
        // The one list fills the cache…
        let lane = HydrangeaStoredHeadKey(head: full)
        #expect(await mesh.client.retainedRootsCache[lane] == roots)
        // …so the next request for the head needs no view, and an older cached list plus the
        // head's tail still completes a newer one.
        #expect(
            await mesh.client.fetchHydrangeaRetainedRoots(for: partial, from: authority) == roots)
        #expect(await bridge.viewOpens == 1)
        let delivered = await poll(timeout: .seconds(10)) { observed.heads }
        #expect(delivered == [full])
        await mesh.stop()
    }

    /// F4: a disconnected peer's received heads are kept `hydrangeaHeadsReceivedRetention` from
    /// the later of their last change and the disconnect, so heads that were stable for hours
    /// while the peer was connected survive its dropping.
    @Test func receivedHeadsOutliveAPeersDisconnectForTheFullRetention() async throws {
        let bridge = RootsBridge(heads: [])
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let time = ManualInstant()
        await mesh.client.setHydrangeaHeadsClock(
            PeerClient.HydrangeaHeadsClock(now: { time.now }))
        let kept = [Self.head(roots: Self.roots(2))]
        let ghost = [Self.head(roots: Self.roots(3))]
        let retention = PeerClient.hydrangeaHeadsReceivedRetention
        // Another set re-runs the prune without touching the peer's own stamp.
        func prune() async { await mesh.client.setHydrangeaHeadsReceived(ghost, for: "ghost") }

        // Received at t0 and stable while connected for longer than the retention.
        await mesh.client.setHydrangeaHeadsReceived(kept, for: mesh.authorityID)
        time.advance(by: retention + .seconds(3_600))
        await prune()
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == kept)

        // The host goes away and the peer disconnects for good.
        await mesh.host.stop()
        let gone = await poll { (await mesh.client.presences()).filter { !$0.connected } }
        #expect(gone.first?.deviceID == mesh.authorityID)

        // Measured from the disconnect, not from the last change: still held just after it, and
        // up to the retention later…
        await prune()
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == kept)
        time.advance(by: retention - .seconds(60))
        await prune()
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == kept)
        // …and dropped once the retention has passed since the disconnect.
        time.advance(by: .seconds(120))
        await prune()
        #expect(await mesh.client.hydrangeaHeadsReceived[mesh.authorityID] == nil)
        await mesh.client.stop()
    }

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

    @Test func aHeaderIsValidAgainstTheHeadAndThePrefixTheClientOffered() {
        let roots = Self.roots(1_000)
        let partial = HydrangeaRetentionRoots.bounded(Self.head(roots: roots), stateSummary: true)
        let digest = HydrangeaRetentionRoots.digest(roots)
        func agrees(_ header: HydrangeaRetentionRootsHeader, have: Int = 0) -> Bool {
            PeerClient.retainedRootsHeader(header, agreesWith: partial, haveCount: have)
        }
        #expect(agrees(.init(count: 1_000, digest: digest, start: 0, end: 936)))
        // The host skips the prefix the client proved it holds, and only that prefix.
        #expect(agrees(.init(count: 1_000, digest: digest, start: 500, end: 936), have: 500))
        #expect(!agrees(.init(count: 1_000, digest: digest, start: 500, end: 936), have: 400))
        #expect(!agrees(.init(count: 1_000, digest: digest, start: 500, end: 936)))
        #expect(!agrees(.init(count: 1_000, digest: digest, start: -1, end: 936)))
        #expect(!agrees(.init(count: 1_000, digest: digest, start: 0, end: 935)))
        #expect(!agrees(.init(count: 999, digest: digest, start: 0, end: 935)))
        #expect(!agrees(.init(count: 1_000, digest: "x", start: 0, end: 936)))
        // A head with no stated count has nothing to agree with.
        #expect(
            !PeerClient.retainedRootsHeader(
                .init(count: 1_000, digest: digest, start: 0, end: 936),
                agreesWith: Self.head(roots: roots), haveCount: 0))
    }

    /// F9: a page-in cancelled while its view is open closes the view, so the host is told and
    /// stops serving a reader that has gone.
    @Test func aCancelledPageInClosesItsView() async throws {
        let full = Self.head(roots: Self.roots(1_000))
        let bridge = RootsBridge(heads: [full], viewBehavior: .silent)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        let outcome = FetchOutcome()
        // The page-in is one task shared by every caller, so it is the task that is cancelled
        // (callers awaiting it are not).
        let pageIn = await mesh.client.startRetainedRootsPageIn(
            partial, from: mesh.authorityID, deliverPartialOnFailure: false)
        Task { outcome.settle((await pageIn.value)?.retention?.retainedRestoreRoots) }
        let opened = await poll { await bridge.viewOpens > 0 ? [true] : [] }
        #expect(opened == [true])
        // Long enough for the client to hold the open view and be waiting on its frames.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(outcome.settled.isEmpty)
        #expect(await bridge.viewCancels == 0)

        pageIn.cancel()
        let settled = await poll(timeout: .seconds(5)) { outcome.settled }
        #expect(settled.count == 1)
        #expect(settled.first.flatMap { $0 } == nil)
        let cancelled = await poll { await bridge.viewCancels > 0 ? [true] : [] }
        #expect(cancelled == [true])
        await mesh.stop()
    }

    // MARK: Harness

    private static func retarget(
        _ head: HydrangeaHead, roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
    }

    private static func headsReply(
        _ requestID: String
    ) -> @Sendable (SyncClient.Event) -> HydrangeaHeadsReply? {
        { event in
            guard case .hydrangeaHeads(let reply) = event, reply.requestID == requestID
            else { return nil }
            return reply
        }
    }

    private static let headAdvance: @Sendable (SyncClient.Event) -> HydrangeaHead? = { event in
        guard case .hydrangeaHeadAdvanced(let head) = event else { return nil }
        return head
    }

    private struct Raw: Sendable {
        let host: SyncHost
        let client: SyncClient
        let log: RootsEventLog
        let channel: RootsCountingChannel
        let handler: ConnectionHandler

        func stop() async {
            await client.disconnect()
            await handler.close()
            await host.stop()
        }
    }

    private static func pairRaw(
        bridge: any SyncHostBridge, caps: WireClientCapabilities
    ) async throws -> Raw {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        try await host.start(listener: ManualListener())
        let payload = await host.beginPairing()
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        let server = RootsCountingChannel(serverCh)
        let handler = ConnectionHandler(
            connection: server, bridge: bridge, identity: identity, store: store, host: host)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac", clientCaps: caps)
        let log = RootsEventLog()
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

private actor RootsEventLog {
    private(set) var events: [SyncClient.Event] = []

    func consume(_ stream: AsyncStream<SyncClient.Event>) {
        Task { [weak self] in
            for await event in stream { await self?.append(event) }
        }
    }

    private func append(_ event: SyncClient.Event) { events.append(event) }
}

/// The host end of a pipe that remembers the largest frame it sent.
private final class RootsCountingChannel: FrameChannel, @unchecked Sendable {
    private let inner: any FrameChannel
    private let lock = NSLock()
    private var largest = 0

    init(_ inner: any FrameChannel) { self.inner = inner }

    var peerDescription: String { inner.peerDescription }
    var transport: SyncTransportHint? { .lan }
    var outboundBacklogBytes: Int? { 0 }
    var largestFrame: Int { lock.withLock { largest } }
    func frames() -> AsyncStream<Data> { inner.frames() }
    func send(_ frame: Data) {
        lock.withLock { largest = max(largest, frame.count) }
        inner.send(frame)
    }
    func close() { inner.close() }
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

/// A clock a test moves by hand.
private final class ManualInstant: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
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

    func releaseViews() {
        viewsGated = false
        let waiters = viewWaiters
        viewWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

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
