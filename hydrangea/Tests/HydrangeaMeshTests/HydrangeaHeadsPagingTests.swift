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

    @Test func aReplyThatFitsIsOnePageAndEncodesAsBefore() throws {
        let reply = HydrangeaHeadsReply(
            requestID: "small", heads: Self.heads(count: 10, idBytes: 64))
        let pages = ConnectionHandler.hydrangeaHeadsPages(
            reply, budget: ConnectionHandler.hydrangeaHeadsPageBudget, wireDialect: .v1)
        #expect(pages == [reply])

        // No page fields on the wire for an unpaged reply: byte-identical to the pre-paging shape.
        struct Legacy: Encodable {
            let requestID: String
            let heads: [HydrangeaHead]
        }
        #expect(try CBOREncoder().encode(reply)
            == CBOREncoder().encode(Legacy(requestID: reply.requestID, heads: reply.heads)))
        let decoded = try CBORDecoder().decode(
            HydrangeaHeadsReply.self, from: CBOREncoder().encode(reply))
        #expect(decoded.pageIndex == 0 && decoded.pageCount == 1 && decoded.isLastPage)
    }

    @Test func pagedFieldsRoundTrip() throws {
        let page = HydrangeaHeadsReply(
            requestID: "p", heads: Self.heads(count: 2, idBytes: 8), pageIndex: 3, pageCount: 5)
        let decoded = try CBORDecoder().decode(
            HydrangeaHeadsReply.self, from: CBOREncoder().encode(page))
        #expect(decoded == page)
        #expect(!decoded.isLastPage)
    }

    @Test func thePagingCapabilityIsAdvertisedAndEncodedOnlyWhenSet() throws {
        let config = PeerClient.Config(deviceID: "peer", deviceLabel: "Peer Mac")
        #expect(config.clientCaps.canPageHydrangeaHeads)
        let plain = WireClientCapabilities(canMirrorHydrangea: true)
        #expect(!plain.canPageHydrangeaHeads)
        let encoded = try CBOREncoder().encode(plain)
        #expect(try CBOREncoder().encode(
            WireClientCapabilities(canMirrorHydrangea: true, canPageHydrangeaHeads: false))
            == encoded)
        let paging = WireClientCapabilities(canMirrorHydrangea: true, canPageHydrangeaHeads: true)
        let decoded = try CBORDecoder().decode(
            WireClientCapabilities.self, from: CBOREncoder().encode(paging))
        #expect(decoded.canPageHydrangeaHeads)
    }

    // MARK: Client reassembly

    @Test func pagesAreHandedOverOnlyAfterTheLast() {
        let heads = Self.heads(count: 6, idBytes: 4)
        var assembly = HydrangeaHeadsAssembly()
        let first = assembly.add(HydrangeaHeadsReply(
            requestID: "r", heads: Array(heads[0..<2]), pageIndex: 0, pageCount: 3))
        let second = assembly.add(HydrangeaHeadsReply(
            requestID: "r", heads: Array(heads[2..<4]), pageIndex: 1, pageCount: 3))
        let last = assembly.add(HydrangeaHeadsReply(
            requestID: "r", heads: Array(heads[4..<6]), appliedProjectPins: [Self.pin(0)],
            pageIndex: 2, pageCount: 3))
        #expect(first == .incomplete)
        #expect(second == .incomplete)
        #expect(last == .complete(HydrangeaHeadsReply(
            requestID: "r", heads: heads, appliedProjectPins: [Self.pin(0)])))
    }

    @Test func anUnpagedReplyCompletesAtOnce() {
        var assembly = HydrangeaHeadsAssembly()
        let reply = HydrangeaHeadsReply(requestID: "r", heads: Self.heads(count: 2, idBytes: 4))
        let outcome = assembly.add(reply)
        #expect(outcome == .complete(reply))
    }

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

    @Test func aPagingClientGetsTheSnapshotInPagesUnderOneMiB() async throws {
        let heads = Self.heads(count: 3_000, idBytes: 1_000)
        let raw = try await Self.pairRaw(bridge: PagingBridge(heads: heads), caps: Self.pagingCaps)

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "paged", projectUUID: nil)))
        let pages = await poll(timeout: .seconds(10)) {
            let all = await raw.log.events.compactMap(Self.headsReply(of: "paged"))
            return all.last?.isLastPage == true ? all : []
        }
        #expect(pages.count > 2)
        #expect(pages.map(\.pageIndex) == Array(0..<pages.count))
        for page in pages { #expect(try Self.sealedSize(page) < Self.mebibyte) }
        #expect(pages.flatMap(\.heads) == heads)
        let done = await poll { await raw.handler.hydrangeaHeadsPagingRequestIDs.isEmpty ? [true] : [] }
        #expect(done == [true])

        await raw.stop()
    }

    /// The common reply, one page's worth, goes out as it is: unpaged and byte-identical, with no
    /// paging task behind it.
    @Test func aSmallReplyToAPagingClientGoesOutDirectly() async throws {
        let heads = Self.heads(count: 20, idBytes: 64)
        let raw = try await Self.pairRaw(bridge: PagingBridge(heads: heads), caps: Self.pagingCaps)

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "small", projectUUID: nil)))
        let replies = await poll { await raw.log.events.compactMap(Self.headsReply(of: "small")) }
        #expect(replies == [HydrangeaHeadsReply(requestID: "small", heads: heads)])
        #expect(await raw.handler.hydrangeaHeadsPagingRequestIDs.isEmpty)

        await raw.stop()
    }

    /// A client without the capability (Canary 1025, the iPhone app) whose snapshot is over the cap
    /// gets an EMPTY heads reply under its requestID: never the oversize frame (which would reset
    /// the link), never a partial snapshot, and never the id-less refusal those builds ignore,
    /// which left their fetch, and the coordinator lane awaiting it, waiting forever.
    @Test func aNonPagingClientWhoseSnapshotIsOverTheCapGetsAnEmptyReply() async throws {
        let heads = Self.heads(count: 9_000, idBytes: 2_000)  // about 18 MB, like 1025's 17.56 MB
        let raw = try await Self.pairRaw(
            bridge: PagingBridge(heads: heads),
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "too-big", projectUUID: nil)))
        let replies = await poll(timeout: .seconds(20)) {
            await raw.log.events.compactMap(Self.headsReply(of: "too-big"))
        }
        #expect(replies.count == 1)
        #expect(replies.first?.heads.isEmpty == true)
        #expect(replies.first?.isLastPage == true)
        #expect(await raw.log.events.compactMap(Self.refusal(of: "too-big")).isEmpty)
        let line = try #require(await raw.handler.lastHeadsNeedPagingLine)
        #expect(line.contains("cannot page heads"))
        #expect(line.contains("9000-head"))

        // Still connected: the next fetch settles the same way and the link keeps serving.
        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "again", projectUUID: nil)))
        let again = await poll(timeout: .seconds(20)) {
            await raw.log.events.compactMap(Self.headsReply(of: "again"))
        }
        #expect(again.first?.heads.isEmpty == true)
        await raw.client.send(.listSessions)
        let listed = await poll {
            await raw.log.events.filter { if case .sessionList = $0 { true } else { false } }
        }
        #expect(!listed.isEmpty)
        #expect(await raw.host.connectedDeviceIDs() == ["mirror-1"])
        #expect(raw.channel.largestFrame <= WireFraming.maxFrameSize)

        await raw.stop()
    }

    /// The paging task parks on outbound capacity mid-snapshot, off the message loop, and
    /// resumes page by page as the transport drains, finishing the snapshot in order.
    @Test func pagingParksOnCapacityAndResumesAsTheLinkDrains() async throws {
        let heads = Self.heads(count: 4_000, idBytes: 1_000)  // about 4 MB, five-plus pages
        let raw = try await Self.pairRaw(
            bridge: PagingBridge(heads: heads), caps: Self.pagingCaps,
            bulkHighWater: 3 * Self.mebibyte / 2, countsSends: true)

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "parked", projectUUID: nil)))
        let parked = await poll(timeout: .seconds(10)) {
            await Self.isParked(raw, paging: "parked") ? [true] : []
        }
        #expect(parked == [true])
        #expect(raw.channel.sentBytes < heads.count * 1_000)  // not all out: it is waiting
        // The message loop is free while the stream waits.
        await raw.client.send(.listSessions)
        let listed = await poll {
            await raw.log.events.filter { if case .sessionList = $0 { true } else { false } }
        }
        #expect(!listed.isEmpty)

        var pages: [HydrangeaHeadsReply] = []
        while pages.last?.isLastPage != true {
            raw.channel.drain()
            let seen = pages.count
            pages = await poll(timeout: .seconds(10)) {
                let all = await raw.log.events.compactMap(Self.headsReply(of: "parked"))
                return all.count > seen ? all : []
            }
            if pages.count <= seen { break }
        }
        #expect(pages.count > 2)
        #expect(pages.map(\.pageIndex) == Array(0..<pages.count))
        #expect(pages.flatMap(\.heads) == heads)
        let done = await poll { await raw.handler.hydrangeaHeadsPagingRequestIDs.isEmpty ? [true] : [] }
        #expect(done == [true])

        await raw.stop()
    }

    /// Pages already sent are followed by the id-less refusal when a later page cannot fit (one
    /// head over the frame cap): the client drops what it holds, and the link stays up.
    @Test func aMultiPageStreamThatHitsAnOversizeHeadEndsWithTheRefusal() async throws {
        var heads = Self.heads(count: 2_000, idBytes: 1_000)
        heads.append(HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: Self.projects[0], stream: .history, sessionID: "huge"),
            manifestID: String(repeating: "z", count: WireFraming.maxFrameSize + 1),
            ownerGeneration: 1, snapshotSeq: 1))
        let raw = try await Self.pairRaw(bridge: PagingBridge(heads: heads), caps: Self.pagingCaps)

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "ends-refused", projectUUID: nil)))
        let refusals = await poll(timeout: .seconds(20)) {
            await raw.log.events.compactMap(Self.refusal(of: "ends-refused"))
        }
        #expect(refusals.count == 1)
        #expect(refusals.first?.id == nil)
        let events = await raw.log.events
        let pages = events.compactMap(Self.headsReply(of: "ends-refused"))
        #expect(pages.count >= 2)
        #expect(pages.allSatisfy { !$0.isLastPage })
        #expect(pages.map(\.pageIndex) == Array(0..<pages.count))
        // The refusal comes after every page.
        let refusalAt = events.lastIndex { Self.refusal(of: "ends-refused")($0) != nil }
        let lastPageAt = events.lastIndex { Self.headsReply(of: "ends-refused")($0) != nil }
        #expect((refusalAt ?? 0) > (lastPageAt ?? .max))
        #expect(raw.channel.largestFrame <= WireFraming.maxFrameSize)
        #expect(await raw.host.connectedDeviceIDs() == ["mirror-1"])

        await raw.stop()
    }

    /// A second fetch for the same scope supersedes the stream still paging the first (the older
    /// request is refused so a client still holding its pages lets go), and that stream sends no
    /// further page; closing the connection ends the one left.
    @Test func aSupersedingFetchAndADisconnectEndThePagingTask() async throws {
        let heads = Self.heads(count: 4_000, idBytes: 1_000)
        let raw = try await Self.pairRaw(
            bridge: PagingBridge(heads: heads), caps: Self.pagingCaps,
            bulkHighWater: 3 * Self.mebibyte / 2, countsSends: true)

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "first", projectUUID: nil)))
        let parked = await poll(timeout: .seconds(10)) {
            await Self.isParked(raw, paging: "first") ? [true] : []
        }
        #expect(parked == [true])

        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "second", projectUUID: nil)))
        let refused = await poll(timeout: .seconds(10)) {
            await raw.log.events.compactMap(Self.refusal(of: "first"))
        }
        #expect(refused.count == 1)
        let replaced = await poll {
            await raw.handler.hydrangeaHeadsPagingRequestIDs == ["second"] ? [true] : []
        }
        #expect(replaced == [true])

        // Let the link drain until the second snapshot is whole: no page of the first follows
        // its refusal.
        var second: [HydrangeaHeadsReply] = []
        while second.last?.isLastPage != true {
            raw.channel.drain()
            let seen = second.count
            second = await poll(timeout: .seconds(10)) {
                let all = await raw.log.events.compactMap(Self.headsReply(of: "second"))
                return all.count > seen ? all : []
            }
            if second.count <= seen { break }
        }
        #expect(second.flatMap(\.heads) == heads)
        let events = await raw.log.events
        let refusalAt = try #require(events.firstIndex { Self.refusal(of: "first")($0) != nil })
        #expect(!events[refusalAt...].contains { Self.headsReply(of: "first")($0) != nil })

        // A third fetch parks again; the disconnect then ends it.
        await raw.client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: "third", projectUUID: nil)))
        let third = await poll(timeout: .seconds(10)) {
            await raw.handler.hydrangeaHeadsPagingRequestIDs == ["third"] ? [true] : []
        }
        #expect(third == [true])
        await raw.client.disconnect()
        let ended = await poll(timeout: .seconds(10)) {
            await raw.handler.hydrangeaHeadsPagingRequestIDs.isEmpty ? [true] : []
        }
        #expect(ended == [true])

        await raw.stop()
    }

    @Test func peerClientReassemblesAPagedReply() async throws {
        let heads = Self.heads(count: 3_000, idBytes: 1_000)
        let pins = [Self.pin(0), Self.pin(1)]
        let mesh = try await Self.connectPeerClient(
            bridge: PagingBridge(heads: heads, appliedPins: pins))

        let reply = try #require(await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID))
        #expect(reply.heads == heads)
        #expect(reply.appliedProjectPins == pins)
        #expect(reply.pageCount == 1)  // handed over as one whole snapshot
        await mesh.stop()
    }

    /// A connection that drops after some pages hands the caller nothing: the coordinator keeps
    /// whatever it last applied and treats the holder as unreachable.
    @Test func aDropMidwayAppliesNothing() async throws {
        let heads = Self.heads(count: 4_000, idBytes: 1_000)  // about 4 MB, five-plus pages
        // The host stalls once a page or two is queued: its high water is under two pages, and
        // the stalled channel never drains.
        let mesh = try await Self.connectPeerClient(
            bridge: PagingBridge(heads: heads), bulkHighWater: 3 * Self.mebibyte / 2)
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let channel = await poll { mesh.listener.channels }.last
        // Barrier: the host's bulk pause is engaged, so its paging task is parked mid-snapshot.
        let paused = await poll(timeout: .seconds(10)) {
            await mesh.host.connectionBacklogDiagnostics().filter(\.bulkPaused)
        }
        #expect(!paused.isEmpty)
        #expect(channel?.sentBytes ?? 0 < heads.count * 1_000)  // the snapshot is not all out
        channel?.close()

        let result = await fetch.value
        #expect(result == nil)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.isEmpty)
        await mesh.stop()
    }

    /// The page deadline counts from the request or the latest page, whichever is later: a reply
    /// whose pages keep coming is never cut off, and one that falls silent for 60 s is (an
    /// injected clock here; the watcher's tick count is the barrier).
    @Test func thePageDeadlineIsAnInactivityDeadline() async throws {
        let bridge = PagingBridge(heads: [], gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let clock = ManualClock()
        await mesh.client.setHydrangeaHeadsClock(.init(
            now: { clock.now() }, tick: .milliseconds(5)))
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let requestID = try #require(await poll { await mesh.client.hydrangeaHeadFetchRequestIDs }.first)

        clock.advance(by: .seconds(59))
        await Self.watcherTicks(mesh.client, past: 2)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs == [requestID])

        // A page at 59 s restarts the clock: at 118 s (59 s after it) the fetch still waits.
        await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
            requestID: requestID, heads: Self.heads(count: 2, idBytes: 4),
            pageIndex: 0, pageCount: 3))
        clock.advance(by: .seconds(59))
        await Self.watcherTicks(mesh.client, past: 2)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs == [requestID])

        // 61 s without a page: settled nil, an unreachable holder.
        clock.advance(by: .seconds(2))
        #expect(await fetch.value == nil)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.isEmpty)
        await bridge.release()
        await mesh.stop()
    }

    /// A page out of order through `PeerClient` (a skipped index, or a page of a reply it never
    /// started) fails the fetch at once rather than hand over a snapshot with a hole.
    @Test func peerClientFailsAFetchOnAPageOutOfOrder() async throws {
        let bridge = PagingBridge(heads: [], gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let heads = Self.heads(count: 4, idBytes: 4)

        let skipped = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let first = try #require(await poll { await mesh.client.hydrangeaHeadFetchRequestIDs }.first)
        await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
            requestID: first, heads: heads, pageIndex: 0, pageCount: 3))
        await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
            requestID: first, heads: heads, pageIndex: 2, pageCount: 3))
        #expect(await skipped.value == nil)

        let midway = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let second = try #require(await poll {
            await mesh.client.hydrangeaHeadFetchRequestIDs.filter { $0 != first }
        }.first)
        await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
            requestID: second, heads: heads, pageIndex: 1, pageCount: 2))
        #expect(await midway.value == nil)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.isEmpty)

        // The host's real (late) answers land on unknown requestIDs and change nothing.
        await bridge.release()
        let connected = await mesh.client.presences().filter(\.connected)
        #expect(connected.map(\.deviceID) == [mesh.authorityID])
        await mesh.stop()
    }

    /// Applying the reply must not regress a head the peer pushed after the fetch went out (the
    /// host built its snapshot once and then sent it page by page): newer pushes replace the
    /// snapshot's head, new keys are added, older ones change nothing, and a same-position push
    /// with another manifest rides beside the snapshot's so the coordinator sees the conflict.
    @Test func headsPushedDuringAFetchAreFoldedInMonotonically() {
        let reply = HydrangeaHeadsReply(
            requestID: "r",
            heads: [Self.advance("a", 3), Self.advance("b", 2), Self.advance("c", 4)],
            appliedProjectPins: [Self.pin(0)])
        let folded = HydrangeaHeadsAssembly.folding([
            Self.advance("a", 5),  // newer: replaces a-3
            Self.advance("b", 1),  // older: ignored
            Self.advance("d", 1),  // new key: added
            Self.advance("c", 4, manifest: "c-4-other"),  // same position: a conflict, kept
            Self.advance("c", 4),  // a repeat of the snapshot's own head: nothing
        ], into: reply)
        #expect(folded.heads.map(\.manifestID).sorted()
            == ["a-5", "b-2", "c-4", "c-4-other", "d-1"])
        #expect(folded.appliedProjectPins == reply.appliedProjectPins)
        #expect(HydrangeaHeadsAssembly.folding([], into: reply) == reply)
    }

    @Test func peerClientFoldsAHeadPushedWhileItsFetchWasInFlight() async throws {
        let stale = Self.advance("a", 3)
        let bridge = PagingBridge(heads: [stale, Self.advance("b", 1)], gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let observed = LineBox()
        await mesh.client.setHydrangeaHeadObserver { head, _ in observed.append(head.manifestID) }
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        _ = try #require(await poll { await mesh.client.hydrangeaHeadFetchRequestIDs }.first)

        // The snapshot is still being produced when the peer pushes a newer `a`.
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 5)))
        let seen = await poll { observed.lines }
        #expect(seen == ["a-5"])
        await bridge.release()

        let reply = try #require(await fetch.value)
        #expect(reply.heads.map(\.manifestID).sorted() == ["a-5", "b-1"])
        await mesh.stop()
    }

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

    /// A capable client whose snapshot cannot be paged under the cap (one head bigger than a
    /// frame) gets the refusal too, and `PeerClient` settles the fetch nil at once.
    @Test func peerClientSettlesARefusedFetchAsNil() async throws {
        let huge = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: Self.projects[0], stream: .history, sessionID: "s"),
            manifestID: String(repeating: "z", count: WireFraming.maxFrameSize + 1),
            ownerGeneration: 1, snapshotSeq: 1)
        let mesh = try await Self.connectPeerClient(bridge: PagingBridge(heads: [huge]))

        let started = ContinuousClock.now
        let reply = await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID)
        #expect(reply == nil)
        #expect(started.duration(to: .now) < PeerClient.hydrangeaHeadsPageDeadline)
        let connected = await mesh.client.presences().filter(\.connected)
        #expect(connected.map(\.deviceID) == [mesh.authorityID])
        await mesh.stop()
    }

    // MARK: Head-advance fan-out

    /// Three advances of one key while the link is behind leave as one frame, the newest.
    @Test func headAdvancesCoalesceToTheNewestPerKeyWhileTheLinkIsBehind() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        let channel = raw.channel

        channel.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        let sentBefore = channel.framesSent
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 1)))
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 2)))
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("b", 1)))
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 3)))
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 2)))  // older: never replaces 3
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("d", 1)))
        // Barrier: the last push is held, so every one before it was handled.
        let held = await poll {
            let ids = await raw.handler.heldHeadAdvanceManifestIDs
            return ids.contains("d-1") ? ids : []
        }
        #expect(held == ["a-3", "b-1", "d-1"])
        #expect(channel.framesSent == sentBefore)  // nothing went out while behind

        channel.setBacklog(0)
        let received = await poll {
            let all = await raw.log.events.compactMap(Self.headAdvance)
            return all.count >= 3 ? all : []
        }
        #expect(received.map(\.manifestID) == ["a-3", "b-1", "d-1"])
        #expect(channel.framesSent == sentBefore + 3)
        #expect(await raw.handler.headAdvanceFlushPending == false)

        // Caught up: the next advance goes out at once, and nothing older trails it.
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("c", 1)))
        let after = await poll {
            let all = await raw.log.events.compactMap(Self.headAdvance)
            return all.count >= 4 ? all : []
        }
        #expect(after.map(\.manifestID) == ["a-3", "b-1", "d-1", "c-1"])

        await raw.stop()
    }

    /// Two held heads at one position with different manifests both go out, in order: the client
    /// marks the key conflicted only when it sees both. A newer head still replaces everything
    /// else held for the key, and a repeat or an older head changes nothing.
    @Test func coalescingKeepsASamePositionConflict() {
        let m1 = Self.advance("a", 1, manifest: "a-1-m1")
        let m2 = Self.advance("a", 1, manifest: "a-1-m2")
        let next = Self.advance("a", 2)

        var held = ConnectionHandler.coalescedHeadAdvances([m1], adding: m2)
        #expect(held == [m1, m2])
        held = ConnectionHandler.coalescedHeadAdvances(held, adding: m1)  // a repeat
        #expect(held == [m1, m2])
        held = ConnectionHandler.coalescedHeadAdvances(held, adding: next)
        #expect(held == [m1, m2, next])
        held = ConnectionHandler.coalescedHeadAdvances(held, adding: m1)  // older
        #expect(held == [m1, m2, next])
        let newest = Self.advance("a", 3)
        #expect(ConnectionHandler.coalescedHeadAdvances(held, adding: newest) == [m1, m2, newest])

        // Without a conflict, newest wins and a same-position repeat is not sent twice.
        let plain = ConnectionHandler.coalescedHeadAdvances([Self.advance("b", 1)], adding: next)
        #expect(plain == [next])
        #expect(ConnectionHandler.coalescedHeadAdvances([next], adding: next) == [next])
    }

    @Test func aHeldConflictIsSentInOrderWhenTheLinkCatchesUp() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        raw.channel.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 1, manifest: "a-1-m1")))
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 1, manifest: "a-1-m2")))
        let held = await poll {
            let ids = await raw.handler.heldHeadAdvanceManifestIDs
            return ids.count == 2 ? ids : []
        }
        #expect(held == ["a-1-m1", "a-1-m2"])

        raw.channel.setBacklog(0)
        let received = await poll {
            let all = await raw.log.events.compactMap(Self.headAdvance)
            return all.count >= 2 ? all : []
        }
        #expect(received.map(\.manifestID) == ["a-1-m1", "a-1-m2"])
        await raw.stop()
    }

    /// Closing the connection ends a flush loop still waiting on a link that is behind, and drops
    /// what it held.
    @Test func theFlushLoopEndsOnClose() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        raw.channel.setBacklog(ConnectionHandler.snapshotDeferBacklogBytes + 1)
        await bridge.push(.hydrangeaHeadAdvanced(Self.advance("a", 1)))
        let held = await poll { await raw.handler.heldHeadAdvanceManifestIDs }
        #expect(held == ["a-1"])
        #expect(await raw.handler.headAdvanceFlushPending)
        let sent = raw.channel.framesSent

        await raw.handler.close()
        #expect(await raw.handler.headAdvanceFlushPending == false)
        #expect(await raw.handler.heldHeadAdvanceManifestIDs.isEmpty)
        raw.channel.setBacklog(0)
        await raw.handler.deliver(.hydrangeaHeadAdvanced(Self.advance("b", 1)))
        #expect(await raw.handler.headAdvanceFlushPending == false)
        #expect(raw.channel.framesSent == sent)
        await raw.stop()
    }

    // MARK: Cast catch-up over the cap

    /// A catch-up batch over the frame cap is halved until each piece fits: `reset` stays on the
    /// first piece, `complete` on the last, and the pieces count up from the batch's index.
    @Test func anOverCapCastCatchUpBatchIsBisected() async throws {
        // A payload byte of 0x61 encodes as two CBOR bytes: each cast is about 10 MiB on the
        // wire, the pair about 20 MiB.
        let big = 5 * Self.mebibyte
        let batch = CastCatchUp(
            originHostID: Self.castOrigin, channel: "activity", mode: .stream, batchIndex: 0,
            casts: [Self.cast(1, bytes: big), Self.cast(2, bytes: big)], complete: true,
            tipSeq: 2, reset: true)
        let raw = try await Self.pairCasting(batches: [batch], tipSeq: 2)

        await raw.client.send(.castSubscribe(CastSubscribe(cursors: [])))
        let pieces = await poll(timeout: .seconds(20)) {
            let all = await raw.log.events.compactMap(Self.castCatchUp)
            return all.last?.complete == true ? all : []
        }
        #expect(pieces.map { $0.casts.map(\.castSeq) } == [[1], [2]])
        #expect(pieces.map(\.batchIndex) == [0, 1])
        #expect(pieces.map(\.reset) == [true, false])
        #expect(pieces.map(\.complete) == [false, true])
        #expect(raw.channel.largestFrame <= WireFraming.maxFrameSize)
        await raw.stop()
    }

    /// One cast over the cap stops its (origin, channel) there: what precedes it is sent, nothing
    /// after it is (that would move the subscriber's cursor past it), and nothing claims complete.
    @Test func aSingleOverCapCastStopsItsChannelWithoutAGap() async throws {
        let batch = CastCatchUp(
            originHostID: Self.castOrigin, channel: "activity", mode: .stream, batchIndex: 0,
            casts: [
                Self.cast(1, bytes: 64),
                Self.cast(2, bytes: WireFraming.maxFrameSize + 1),
                Self.cast(3, bytes: 64),
            ],
            complete: true, tipSeq: 3)
        let raw = try await Self.pairCasting(batches: [batch], tipSeq: 3)

        await raw.client.send(.castSubscribe(CastSubscribe(cursors: [])))
        let first = await poll(timeout: .seconds(20)) {
            await raw.log.events.compactMap(Self.castCatchUp)
        }
        // Barrier: the link answers a later request, so the catch-up pass is over.
        await raw.client.send(.listSessions)
        _ = await poll {
            await raw.log.events.filter { if case .sessionList = $0 { true } else { false } }
        }
        let all = await raw.log.events.compactMap(Self.castCatchUp)
        #expect(first.first?.casts.map(\.castSeq) == [1])
        #expect(all.flatMap { $0.casts.map(\.castSeq) } == [1])
        #expect(all.allSatisfy { !$0.complete })
        await raw.stop()
    }

    // MARK: Review follow-ups

    /// Overlapping reconciles and the trace pass ask one peer for the same scope at once: they
    /// share the one request (a newer request would supersede the older one's stream on the
    /// host), a different scope is its own request, and a fetch asked for after the first
    /// settled is a new one.
    @Test func concurrentFetchesOfOneScopeShareOneReply() async throws {
        let heads = Self.heads(count: 20, idBytes: 64)
        let bridge = PagingBridge(heads: heads, gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let first = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let second = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let scoped = Task {
            await mesh.client.fetchHydrangeaHeadsReply(
                projectUUID: Self.projects[0], from: mesh.authorityID)
        }
        let shared = await poll {
            let counts = await mesh.client.hydrangeaHeadFetchWaiterCounts
            return counts.values.sorted() == [1, 2] ? [true] : []
        }
        #expect(shared == [true])
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.count == 2)

        await bridge.release()
        let one = try #require(await first.value)
        let two = try #require(await second.value)
        let project = try #require(await scoped.value)
        #expect(one == two)
        #expect(one.heads == heads)
        #expect(project.heads == heads.filter { $0.key.projectUUID == Self.projects[0] })
        #expect(await bridge.headsRequests == 2)  // one for each scope, not one per caller
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.isEmpty)

        let later = try #require(await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID))
        #expect(later.heads == heads)
        #expect(later.requestID != one.requestID)
        #expect(await bridge.headsRequests == 3)
        await mesh.stop()
    }

    /// One joined caller giving up leaves the others waiting; the fetch is abandoned only when
    /// the last caller is gone.
    @Test func aCancelledJoinerDoesNotAbandonTheSharedFetch() async throws {
        let heads = Self.heads(count: 6, idBytes: 8)
        let bridge = PagingBridge(heads: heads, gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let leaver = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let stayer = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let both = await poll {
            await mesh.client.hydrangeaHeadFetchWaiterCounts.values.sorted() == [2] ? [true] : []
        }
        #expect(both == [true])

        leaver.cancel()
        #expect(await leaver.value == nil)
        #expect(await mesh.client.hydrangeaHeadFetchWaiterCounts.values.sorted() == [1])

        await bridge.release()
        #expect(try #require(await stayer.value).heads == heads)
        #expect(await mesh.client.hydrangeaHeadFetchRequestIDs.isEmpty)
        await mesh.stop()
    }

    /// The push may predate the host evicting that project (the full report omits it), so it is
    /// not added back; a push for a project the snapshot carries still is.
    @Test func aPushIsFoldedInOnlyWhenTheSnapshotCarriesItsProject() {
        let carried = Self.advance("a", 3)  // projects[0]
        let reply = HydrangeaHeadsReply(requestID: "r", heads: [carried])
        let evicted = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: Self.projects[1], stream: .history, sessionID: "gone"),
            manifestID: "gone-1", ownerGeneration: 1, snapshotSeq: 1)
        let folded = HydrangeaHeadsAssembly.folding(
            [evicted, Self.advance("new", 1)], into: reply)
        #expect(folded.heads.map(\.manifestID).sorted() == ["a-3", "new-1"])
        #expect(!folded.heads.contains { $0.key.projectUUID == Self.projects[1] })
        // An empty snapshot carries no project, so nothing is added to it.
        let empty = HydrangeaHeadsAssembly.folding(
            [Self.advance("new", 1)], into: HydrangeaHeadsReply(requestID: "r", heads: []))
        #expect(empty.heads.isEmpty)
    }

    /// The deadline watcher ends with its fetch: cancelled when the reply lands, not left
    /// sleeping out the deadline holding the client.
    @Test func theDeadlineWatcherIsCancelledWhenTheFetchSettles() async throws {
        let bridge = PagingBridge(heads: Self.heads(count: 4, idBytes: 8), gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let watcher = try #require(
            await poll { Array(await mesh.client.hydrangeaHeadWatcherTasks.values) }.first)
        #expect(!watcher.isCancelled)

        await bridge.release()
        #expect(await fetch.value != nil)
        #expect(await mesh.client.hydrangeaHeadWatcherTasks.isEmpty)
        #expect(watcher.isCancelled)
        await watcher.value  // returns at once rather than after the 60 s deadline
        await mesh.stop()
    }

    /// A fetch that fails ends its watcher the same way.
    @Test func theDeadlineWatcherEndsWhenTheFetchFails() async throws {
        let bridge = PagingBridge(heads: [], gated: true)
        let mesh = try await Self.connectPeerClient(bridge: bridge)
        let fetch = Task {
            await mesh.client.fetchHydrangeaHeadsReply(projectUUID: nil, from: mesh.authorityID)
        }
        let requestID = try #require(await poll { await mesh.client.hydrangeaHeadFetchRequestIDs }.first)
        let watcher = try #require(
            await poll { Array(await mesh.client.hydrangeaHeadWatcherTasks.values) }.first)
        await mesh.client.receiveHydrangeaHeadsPage(HydrangeaHeadsReply(
            requestID: requestID, heads: [], pageIndex: 1, pageCount: 2))  // out of order
        #expect(await fetch.value == nil)
        #expect(watcher.isCancelled)
        await watcher.value
        #expect(await mesh.client.hydrangeaHeadWatcherTasks.isEmpty)
        await bridge.release()
        await mesh.stop()
    }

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

    /// The host's bound is the client's: 64 pages, 64 MiB, each page sized by the connection's
    /// wire dialect encoder on both sides.
    @Test func theHostBoundMatchesTheClientAssemblyBound() throws {
        func pages(_ count: Int) -> [HydrangeaHeadsReply] {
            (0..<count).map {
                HydrangeaHeadsReply(
                    requestID: "r", heads: Self.heads(count: 1, idBytes: 8),
                    pageIndex: $0, pageCount: count)
            }
        }
        func exceeds(_ pages: [HydrangeaHeadsReply], maxBytes: Int) -> Bool {
            ConnectionHandler.exceedsHydrangeaHeadsBound(
                pages, wireDialect: .v2, maxPages: HydrangeaHeadsAssembly.maxPages,
                maxBytes: maxBytes)
        }
        #expect(!exceeds(pages(64), maxBytes: HydrangeaHeadsAssembly.maxBytes))
        #expect(exceeds(pages(65), maxBytes: HydrangeaHeadsAssembly.maxBytes))

        let two = pages(2)
        let sizes = try two.map { try CBOREncoder(wireDialect: .v2).encode($0).count }
        #expect(!exceeds(two, maxBytes: sizes.reduce(0, +)))
        #expect(exceeds(two, maxBytes: sizes.reduce(0, +) - 1))

        // The client counts the same bytes for the same pages.
        var assembly = HydrangeaHeadsAssembly()
        _ = assembly.add(two[0], wireDialect: .v2)
        _ = assembly.add(two[1], wireDialect: .v2)
        #expect(assembly.bytesReceived == sizes.reduce(0, +))
    }

    // MARK: Harness

    private static let pagingCaps = WireClientCapabilities(
        canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true, canPageHydrangeaHeads: true)

    private static func advance(
        _ session: String, _ seq: UInt64, manifest: String? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projects[0], stream: .history, sessionID: session),
            manifestID: manifest ?? "\(session)-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }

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

    private static let headAdvance: @Sendable (SyncClient.Event) -> HydrangeaHead? = { event in
        guard case .hydrangeaHeadAdvanced(let head) = event else { return nil }
        return head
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

    /// Whether the handler's bulk pause is engaged with `paging` the one heads stream in flight.
    private static func isParked(_ raw: Raw, paging requestID: String) async -> Bool {
        let paused = await raw.handler.backlogDiagnostics().bulkPaused
        let paging = await raw.handler.hydrangeaHeadsPagingRequestIDs
        return paused && paging == [requestID]
    }

    /// Waits until the client's heads watcher has looked `count` more times.
    private static func watcherTicks(_ client: PeerClient, past count: Int) async {
        let start = await client.hydrangeaHeadsWatchTicks
        _ = await poll { await client.hydrangeaHeadsWatchTicks >= start + count ? [true] : [] }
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

    private static func pairCasting(batches: [CastCatchUp], tipSeq: UInt64) async throws -> Raw {
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canCast: true))
        await bridge.setCastCatchUp(
            tips: [CastTip(
                originHostID: castOrigin, channel: "activity", mode: .stream, tipSeq: tipSeq,
                floorSeq: 1)],
            batches: ["\(castOrigin)/activity": batches])
        return try await pairRaw(
            bridge: bridge, caps: WireClientCapabilities(mesh: 1, canCast: true))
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

/// A clock a test moves by hand.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var offset: Duration = .zero
    func now() -> ContinuousClock.Instant { lock.withLock { start.advanced(by: offset) } }
    func advance(by duration: Duration) { lock.withLock { offset += duration } }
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

    @Test func theDigestFieldsAreEncodedOnlyWhenSet() throws {
        let plain = HydrangeaHeadsFetch(requestID: "r", projectUUID: nil)
        let json = String(decoding: try ProtocolJSON.encode(plain), as: UTF8.self)
        #expect(!json.contains("projectDigests"))
        let reply = HydrangeaHeadsReply(requestID: "r", heads: [])
        #expect(!String(decoding: try ProtocolJSON.encode(reply), as: UTF8.self)
            .contains("unchangedProjects"))
        let caps = String(decoding: try ProtocolJSON.encode(Self.pagingCaps), as: UTF8.self)
        #expect(!caps.contains("canDigestHydrangeaHeads"))

        let withDigests = HydrangeaHeadsFetch(
            requestID: "r", projectUUID: nil,
            projectDigests: [HydrangeaProjectHeadsDigest(projectUUID: Self.projects[0], digest: "d")])
        let decoded = try CBORDecoder().decode(
            HydrangeaHeadsFetch.self, from: CBOREncoder().encode(withDigests))
        #expect(decoded == withDigests)
        let marked = HydrangeaHeadsReply(
            requestID: "r", heads: [], unchangedProjects: [Self.projects[1]])
        #expect(try CBORDecoder().decode(
            HydrangeaHeadsReply.self, from: CBOREncoder().encode(marked)) == marked)
        let decodedCaps = try CBORDecoder().decode(
            WireClientCapabilities.self, from: CBOREncoder().encode(Self.digestCaps))
        #expect(decodedCaps.canDigestHydrangeaHeads)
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

    /// The headline: a `PeerClient` that reconnects to a host whose heads have not moved
    /// exchanges digests, not heads, and still hands its caller the whole snapshot.
    @Test func aReconnectWithNothingChangedMovesUnderTwoKilobytesOfHeads() async throws {
        let heads = Self.digestHeads(projects: 4, perProject: 50, idBytes: 64)
        let bridge = DigestBridge(heads: heads)
        let mesh = try await Self.connectDigestPeer(bridge: bridge)
        let first = try #require(mesh.listener.channels.last)
        let beforeFull = first.sentBytes
        let full = try #require(await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID))
        let fullBytes = first.sentBytes - beforeFull
        #expect(Set(full.heads) == Set(heads))

        first.close()
        let second = try #require(await poll(timeout: .seconds(10)) { () -> [StallableChannel] in
            let channels = mesh.listener.channels
            guard channels.count >= 2,
                !(await mesh.client.presences().filter(\.connected)).isEmpty
            else { return [] }
            return [channels[channels.count - 1]]
        }.first)
        let beforeDelta = second.sentBytes
        let again = try #require(await mesh.client.fetchHydrangeaHeadsReply(
            projectUUID: nil, from: mesh.authorityID))
        let replyBytes = second.sentBytes - beforeDelta
        #expect(Set(again.heads) == Set(heads))

        // What the client sent: the fetch with one digest per project, sealed (16-byte tag).
        let request = HydrangeaHeadsFetch(
            requestID: UUID().uuidString, projectUUID: nil,
            projectDigests: HydrangeaHeadsDigest.digests(byProject: heads).map {
                HydrangeaProjectHeadsDigest(projectUUID: $0.key, digest: $0.value)
            })
        let requestBytes = try CBOREncoder().encode(ClientMsg.fetchHydrangeaHeads(request)).count
            + 16
        print("reconnect heads bytes: request=\(requestBytes) reply=\(replyBytes) "
            + "(first fetch: reply=\(fullBytes))")
        #expect(requestBytes + replyBytes < 2 * 1024)
        #expect(fullBytes > 10 * (requestBytes + replyBytes))
        #expect(await bridge.headsRequests == 2)
        await mesh.stop()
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

    /// Every advance goes through the coalescer, so with an empty backlog a burst still leaves
    /// at most the budget per tick, in held order, and no frame is over 1 MiB.
    @Test func theHeadFlushSendsAtMostItsBudgetPerTickAndNoFrameOverOneMiB() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        let budget = 64 * 1024
        await raw.handler.setHeadAdvanceFlushBudget(budget)
        let padding = String(repeating: "x", count: 10_000)
        let heads = (0..<40).map { Self.advance("s\($0)", 1, manifest: "s\($0)-\(padding)") }
        for head in heads { await bridge.push(.hydrangeaHeadAdvanced(head)) }

        let received = await poll(timeout: .seconds(20)) {
            let all = await raw.log.events.compactMap(Self.headAdvance)
            return all.count >= heads.count ? all : []
        }
        #expect(received.map(\.manifestID) == heads.map(\.manifestID))
        let ticks = await raw.handler.headAdvanceTickBytes
        #expect(ticks.allSatisfy { $0 <= budget })
        #expect(ticks.filter { $0 > 0 }.count >= heads.count * 10_000 / budget)
        #expect(raw.channel.largestFrame <= Self.mebibyte)
        #expect(ConnectionHandler.headAdvanceFlushBudgetBytes == Self.mebibyte)
        await raw.stop()
    }

    /// Past the connect budget, unsolicited sends wait for the window to close: head advances
    /// stay held, a fan-out snapshot is owed, a register push is kept. What the client asks for
    /// still goes at once, and one line says what was deferred.
    @Test func theConnectCapDefersUnsolicitedPushesAndLogsOnce() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        let cap = 8 * 1024
        await raw.handler.setConnectPushCap(bytes: cap, window: .seconds(5))
        let padding = String(repeating: "y", count: 2_000)
        let heads = (0..<8).map { Self.advance("c\($0)", 1, manifest: "c\($0)-\(padding)") }
        for head in heads { await raw.handler.deliver(.hydrangeaHeadAdvanced(head)) }
        let held = await raw.handler.heldHeadAdvanceManifestIDs
        #expect(!held.isEmpty)
        #expect(held.count < heads.count)
        #expect(held == heads.suffix(held.count).map(\.manifestID))

        await raw.handler.deliver(.sessionList([]))
        // Over `connectSmallPushBytes`: a small one would go out through the hold.
        await raw.handler.deliverAgentAuthStatus(Self.authStatus("held", padding: 20_000))
        // The client asking for its chat list is answered at once, cap or not.
        await raw.client.send(.listSessions)
        let isList: @Sendable (SyncClient.Event) -> Bool = {
            if case .sessionList = $0 { true } else { false }
        }
        let isAuth: @Sendable (SyncClient.Event) -> Bool = {
            if case .agentAuthStatus = $0 { true } else { false }
        }
        let answered = await poll { await raw.log.events.filter(isList) }
        #expect(answered.count == 1)
        // Sent before the answer, it would have arrived before it.
        #expect(await raw.log.events.filter(isAuth).isEmpty)
        #expect(await raw.handler.lastConnectDeferralLine == nil)

        let all = await poll(timeout: .seconds(15)) {
            let got = await raw.log.events.compactMap(Self.headAdvance)
            return got.count >= heads.count ? got : []
        }
        #expect(all.map(\.manifestID) == heads.map(\.manifestID))
        let auth = await poll(timeout: .seconds(5)) { await raw.log.events.filter(isAuth) }
        #expect(auth.count == 1)
        let line = try #require(await poll(timeout: .seconds(5)) {
            await raw.handler.lastConnectDeferralLine.map { [$0] } ?? []
        }.first)
        #expect(line.contains("of \(cap) unsolicited bytes"))
        #expect(line.contains("hydrangeaHeadAdvanced=1"))
        #expect(line.contains("sessionList=1"))
        #expect(line.contains("agentAuthStatus=1"))
        #expect(await raw.handler.connectDeferralLogCount == 1)
        // The owed fan-out copy was settled by the client's own request.
        #expect(await raw.log.events.filter(isList).count == 1)
        await raw.stop()
    }

    private static func authStatus(_ label: String, padding: Int) -> [WireProviderAuthStatus] {
        [WireProviderAuthStatus(
            provider: .claude, name: "Claude", installed: true, authenticated: true,
            accountLabel: label + String(repeating: "a", count: padding))]
    }

    /// The account labels of the `agentAuthStatus` pushes `log` holds, in arrival order.
    private static func authLabels(_ log: EventLog) async -> [String] {
        await log.events.compactMap { event -> String? in
            guard case .agentAuthStatus(let statuses) = event else { return nil }
            return statuses.first?.accountLabel.map { String($0.prefix(3)) }
        }
    }

    /// A deferred auth status followed by a newer one: the newer is queued behind it, not sent
    /// past it, so the older copy never lands after the newer and overwrites it.
    @Test func aNewerPushWaitsBehindAnOlderDeferredCopyOfItsKind() async throws {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        await raw.handler.setConnectPushCap(bytes: 8 * 1024, window: .milliseconds(800))
        await raw.handler.deliverAgentAuthStatus(Self.authStatus("old", padding: 20_000))
        // Small: admitted on its own, but an older copy of its kind is still deferred.
        await raw.handler.deliverAgentAuthStatus(Self.authStatus("new", padding: 0))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await Self.authLabels(raw.log).isEmpty)

        let labels = await poll(timeout: .seconds(10)) { () -> [String] in
            let labels = await Self.authLabels(raw.log)
            return labels.count >= 2 ? labels : []
        }
        #expect(labels == ["old", "new"])
        await raw.stop()
    }

    /// While the cap holds, a revocation and a small push of another kind go out at once; the
    /// oversize snapshot that was deferred stays deferred.
    @Test func aRevocationAndSmallPushesBypassTheConnectHoldWhileTheSessionListStaysDeferred()
        async throws
    {
        let bridge = PagingBridge(heads: [])
        let raw = try await Self.pairRaw(
            bridge: bridge,
            caps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true))
        await raw.handler.setConnectPushCap(bytes: 8 * 1024, window: .seconds(30))
        let summary = WireSessionSummary(
            sessionID: SessionID(rawValue: "held-list"), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running,
            title: String(repeating: "t", count: 12 * 1024), branch: "nucleic/held-list",
            lastSeq: 1, diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await raw.handler.deliver(.sessionList([summary]))  // over the 8 KiB budget: deferred
        await raw.handler.deliverAgentAuthStatus(Self.authStatus("sml", padding: 0))
        let tombstone = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(), originDeviceID: "revoker")
        await raw.handler.deliverCredentialRevocation([tombstone])

        let isRevoked: @Sendable (SyncClient.Event) -> Bool = {
            if case .credentialRevoked = $0 { true } else { false }
        }
        let revoked = await poll(timeout: .seconds(5)) { await raw.log.events.filter(isRevoked) }
        #expect(revoked.count == 1)
        #expect(await Self.authLabels(raw.log) == ["sml"])
        let isList: @Sendable (SyncClient.Event) -> Bool = {
            if case .sessionList = $0 { true } else { false }
        }
        #expect(await raw.log.events.filter(isList).isEmpty)
        await raw.stop()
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
