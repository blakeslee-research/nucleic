import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaProtocol

/// OPT-0.1b: a connection encoded the same message up to three times on its way out (to size it
/// for the connect cap, to size it again for the cap check, and to seal it), a paged heads reply
/// encoded every page whole again to check the assembly bound, and every send walked a `Mirror`
/// to name its kind. The bytes sealed, the pages, and every size-limit answer must stay what they
/// were; these tests hold the new code to references kept here as the old code.
@Suite struct ConnectionHandlerEncodeCountTests {
    // MARK: kindName / verbName

    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeaMeshTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // package root
    }

    /// The label the old `kindName` / `verbName` returned.
    private static func reflectedName<T>(_ value: T) -> String {
        Mirror(reflecting: value).children.first?.label ?? String(describing: value)
    }

    /// Every message kind of the protocol ABI corpus, in both dialects, decoded from its pinned
    /// JSON: one instance per case (the corpus test pins that it covers every case but
    /// `HostMsg.unknown`, which is added here).
    private static func corpus<T: Decodable>(_ type: T.Type, direction: String) throws -> [T] {
        var messages: [T] = []
        for dialect in ["v1", "v2"] {
            let directory = packageRoot.appendingPathComponent(
                "fixtures/protocol-abi/\(dialect)/\(direction)", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasSuffix(".json") }.sorted()
            for name in names {
                let data = try Data(contentsOf: directory.appendingPathComponent(name))
                messages.append(try ProtocolJSON.decode(T.self, from: data))
            }
        }
        return messages
    }

    @Test func kindNameMatchesTheReflectedNameForEveryCase() throws {
        let host = try Self.corpus(HostMsg.self, direction: "host") + [
            .unknown("something-newer"), .pong,
        ]
        // Both dialects of the corpus: 61 kinds twice (plus the two added above).
        #expect(host.count >= 2 * 61)
        var names: Set<String> = []
        for message in host {
            let expected = Self.reflectedName(message)
            #expect(ConnectionHandler.kindName(message) == expected)
            names.insert(expected)
        }
        // The one kind whose wire discriminator differs from its case name keeps its case name.
        #expect(names.contains("transcriptFetchComplete"))
        #expect(!names.contains("transcriptComplete"))
        // Dialect-named kinds keep the case name too (not `carbonHeads`).
        #expect(names.contains("hydrangeaHeads"))
        #expect(!names.contains("carbonHeads"))
    }

    @Test func verbNameMatchesTheReflectedNameForEveryClientVerb() throws {
        let client = try Self.corpus(ClientMsg.self, direction: "client")
        #expect(client.count >= 2 * 83)
        for message in client {
            #expect(ConnectionHandler.verbName(message) == Self.reflectedName(message))
        }
    }

    // MARK: Sealing a pre-encoded plaintext

    private static func establishedHostSessions() throws -> (
        first: SecureSession, second: SecureSession, phone: SecureSession
    ) {
        let host = DeviceIdentity()
        let phone = DeviceIdentity()
        let psk = PairingPayload.freshSecret()
        let initiator = NoiseSession.makeInitiator(
            identity: phone, hostStaticKey: host.staticPublicKey, psk: psk)
        let responder = NoiseSession.makeResponder(identity: host, psk: psk)
        var turn = initiator
        var other = responder
        while !initiator.isComplete || !responder.isComplete {
            _ = try other.read(try turn.write())
            swap(&turn, &other)
        }
        // Two host sessions out of one handshake: the same keys and the same (zero) nonce.
        return (try responder.session(), try responder.session(), try initiator.session())
    }

    /// A UUID drawn from `rng` (every UUID encodes as the same 36 characters, so sizes do not
    /// change), so a failing case replays with the same bytes.
    private static func uuid(_ rng: inout SeededGenerator) -> UUID {
        var bytes: [UInt8] = []
        for _ in 0..<2 {
            let word = rng.next()
            for shift in stride(from: 0, to: 64, by: 8) {
                bytes.append(UInt8(truncatingIfNeeded: word >> UInt64(shift)))
            }
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The UUID of `seed`: the same one every run.
    private static func uuid(seed: Int) -> UUID {
        var rng = SeededGenerator(seed: UInt64(seed))
        return uuid(&rng)
    }

    private static func blobMessage(_ index: Int) -> HostMsg {
        .hydrangeaManifestData(HydrangeaBlobData(
            requestID: "r\(index)", projectUUID: uuid(seed: index), id: "id-\(index)",
            blob: Data((0..<(100 + index)).map { UInt8($0 & 0xFF) })))
    }

    @Test(arguments: [CBOREncoder.Options(), .dataAsByteString])
    func sealingAnEncodedPlaintextGivesTheFrameSealingTheMessageGives(
        options: CBOREncoder.Options
    ) throws {
        let sessions = try Self.establishedHostSessions()
        for index in 0..<4 {
            let message = Self.blobMessage(index)
            let viaMessage = try sessions.first.seal(
                message, wireDialect: .v2, encoderOptions: options,
                maxFrameSize: WireFraming.maxFrameSize)
            let plaintext = try CBOREncoder(wireDialect: .v2, options: options).encode(message)
            let viaPlaintext = try sessions.second.seal(
                plaintext: plaintext, kind: "", maxFrameSize: WireFraming.maxFrameSize)
            // The same key and nonce at every step: the same ciphertext, byte for byte.
            #expect(viaPlaintext == viaMessage)
            #expect(try sessions.phone.open(HostMsg.self, from: viaPlaintext) == message)
        }
    }

    @Test func anOversizePlaintextThrowsTheSameErrorAndLeavesTheNonceAlone() throws {
        let sessions = try Self.establishedHostSessions()
        let big = HostMsg.error(WireError(
            code: .backpressure, message: String(repeating: "x", count: 4096)))
        let plaintext = try CBOREncoder(wireDialect: .v2).encode(big)
        var viaMessage: WireFraming.OutboundFrameTooLarge?
        var viaPlaintext: WireFraming.OutboundFrameTooLarge?
        do { _ = try sessions.first.seal(big, wireDialect: .v2, maxFrameSize: 1024) } catch {
            viaMessage = error as? WireFraming.OutboundFrameTooLarge
        }
        do {
            _ = try sessions.second.seal(plaintext: plaintext, kind: "", maxFrameSize: 1024)
        } catch {
            viaPlaintext = error as? WireFraming.OutboundFrameTooLarge
        }
        #expect(viaMessage != nil)
        #expect(viaPlaintext == viaMessage)
        #expect(viaPlaintext?.size == plaintext.count + 16)

        // The refusal moved neither session's nonce: the next frame is the first frame, and the
        // phone (which has opened nothing yet) authenticates it.
        let pong = HostMsg.pong
        let next = try sessions.second.seal(
            plaintext: try CBOREncoder(wireDialect: .v2).encode(pong), kind: "",
            maxFrameSize: 1024)
        #expect(next == (try sessions.first.seal(pong, wireDialect: .v2, maxFrameSize: 1024)))
        #expect(try sessions.phone.open(HostMsg.self, from: next) == pong)
    }

    // MARK: Heads pages and sizes

    private static func randomString(_ rng: inout SeededGenerator, max: Int) -> String {
        let pool = Array("abcdefghijklmnopqrstuvwxyz0123456789-_/ é☃")
        return String((0..<Int.random(in: 0...max, using: &rng)).map {
            _ in pool.randomElement(using: &rng)!
        })
    }

    private static func randomHead(_ rng: inout SeededGenerator) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: UUID(uuid: (
                    UInt8.random(in: 0...255, using: &rng), 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
                    13, 14, UInt8.random(in: 0...255, using: &rng))),
                stream: HydrangeaStreamKind.allCases.randomElement(using: &rng)!,
                sessionID: Bool.random(using: &rng) ? randomString(&rng, max: 40) : nil),
            manifestID: randomString(&rng, max: Bool.random(using: &rng) ? 8 : 900),
            ownerGeneration: [0, 1, 23, 24, 255, 256, 65_535, 65_536, UInt64.max]
                .randomElement(using: &rng)!,
            snapshotSeq: UInt64.random(
                in: 0...(UInt64.max >> UInt64(Int.random(in: 0...63, using: &rng))), using: &rng),
            keyMissing: Bool.random(using: &rng),
            retention: Bool.random(using: &rng)
                ? nil
                : HydrangeaHeadRetention(
                    retainedRestoreRoots: [], retainedRestoreRootCount: Bool.random(using: &rng) ? 7 : nil,
                    retainedRestoreRootsDigest: Bool.random(using: &rng) ? "abc123" : nil),
            ownerDeviceID: Bool.random(using: &rng) ? randomString(&rng, max: 30) : nil,
            keyGeneration: Bool.random(using: &rng) ? UInt64.random(in: 0...400, using: &rng) : nil)
    }

    private static func randomPin(_ rng: inout SeededGenerator) -> HydrangeaAppliedProjectPin {
        HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: randomString(&rng, max: 20)), sourceProjectUUID: uuid(&rng),
            writerDeviceID: randomString(&rng, max: 30),
            historyManifestID: randomString(&rng, max: 60),
            rootCheckoutManifestID: randomString(&rng, max: 60))
    }

    private static func randomReply(_ rng: inout SeededGenerator, heads: Int) -> HydrangeaHeadsReply {
        HydrangeaHeadsReply(
            requestID: randomString(&rng, max: 50),
            heads: (0..<heads).map { _ in randomHead(&rng) },
            appliedProjectPins: (0..<Int.random(in: 0...3, using: &rng)).map { _ in randomPin(&rng) },
            unchangedProjects: (0..<Int.random(in: 0...4, using: &rng)).map { _ in uuid(&rng) })
    }

    @Test func theCborArrayHeaderWidthMatchesTheEncoder() throws {
        for count in [0, 1, 23, 24, 255, 256, 65_535, 65_536] {
            let encoded = try CBOREncoder().encode([Int](repeating: 0, count: count))
            #expect(
                encoded.count == count + ConnectionHandler.cborArrayHeaderBytes(count: count),
                "array of \(count)")
        }
    }

    /// The page size taken from the heads' own sizes is what a fresh encode of the page gives,
    /// for random heads and pins, both dialects, every page shape, and head counts that cross
    /// the array-header widths (23/24, 255/256).
    @Test(arguments: [HydrangeaWireDialect.v1, .v2], [0, 1, 2, 23, 24, 25, 255, 256, 257, 300])
    func aPageSizeFromItsHeadsEqualsAFreshEncode(
        dialect: HydrangeaWireDialect, headCount: Int
    ) throws {
        var rng = SeededGenerator(seed: UInt64(headCount) * 31 + UInt64(dialect.rawValue))
        let encoder = CBOREncoder(wireDialect: dialect)
        for round in 0..<6 {
            var reply = Self.randomReply(&rng, heads: headCount)
            // Page shapes: unpaged, a middle page, the last page with pins and unchanged projects.
            switch round % 3 {
            case 1:
                reply = HydrangeaHeadsReply(
                    requestID: reply.requestID, heads: reply.heads, pageIndex: 3, pageCount: 9)
            case 2:
                reply = HydrangeaHeadsReply(
                    requestID: reply.requestID, heads: reply.heads,
                    appliedProjectPins: reply.appliedProjectPins, pageIndex: 8, pageCount: 9,
                    unchangedProjects: reply.unchangedProjects)
            default: break
            }
            let sizes: [Int?] = reply.heads.map { try? encoder.encode($0).count }
            let fresh = try encoder.encode(reply).count
            #expect(
                ConnectionHandler.pageSizeFromHeads(
                    reply, headSizes: sizes[...], wireDialect: dialect) == fresh)
        }
    }

    @Test func aPageWithAHeadThatDoesNotEncodeHasNoSize() {
        var rng = SeededGenerator(seed: 5)
        let reply = Self.randomReply(&rng, heads: 3)
        #expect(ConnectionHandler.pageSizeFromHeads(
            reply, headSizes: [10, nil, 10][...], wireDialect: .v2) == nil)
        // Sizes that are not one per head are refused rather than summed.
        #expect(ConnectionHandler.pageSizeFromHeads(
            reply, headSizes: [10][...], wireDialect: .v2) == nil)
    }

    // The unmodified helpers, as references.

    private static func referencePages(
        _ reply: HydrangeaHeadsReply, budget: Int, wireDialect: HydrangeaWireDialect
    ) -> [HydrangeaHeadsReply] {
        let encoder = CBOREncoder(wireDialect: wireDialect)
        let pinBytes = reply.appliedProjectPins.reduce(0) {
            $0 + ((try? encoder.encode($1).count) ?? budget)
        } + (reply.unchangedProjects.isEmpty
            ? 0 : (try? encoder.encode(reply.unchangedProjects).count) ?? budget)
        var groups: [[HydrangeaHead]] = []
        var current: [HydrangeaHead] = []
        var used = 0
        for head in reply.heads {
            let size = (try? encoder.encode(head).count) ?? budget
            if !current.isEmpty, used + size > budget {
                groups.append(current)
                current = []
                used = 0
            }
            current.append(head)
            used += size
        }
        if !current.isEmpty, used + pinBytes > budget {
            groups.append(current)
            current = []
        }
        groups.append(current)
        guard groups.count > 1 else { return [reply] }
        return groups.enumerated().map { index, heads in
            HydrangeaHeadsReply(
                requestID: reply.requestID, heads: heads,
                appliedProjectPins: index == groups.count - 1 ? reply.appliedProjectPins : [],
                pageIndex: index, pageCount: groups.count,
                unchangedProjects: index == groups.count - 1 ? reply.unchangedProjects : [])
        }
    }

    private static func referenceExceedsBound(
        _ pages: [HydrangeaHeadsReply], wireDialect: HydrangeaWireDialect,
        maxPages: Int, maxBytes: Int
    ) -> Bool {
        guard pages.count <= maxPages else { return true }
        let encoder = CBOREncoder(wireDialect: wireDialect)
        var total = 0
        for page in pages {
            total += (try? encoder.encode(page).count) ?? maxBytes + 1
            if total > maxBytes { return true }
        }
        return false
    }

    /// Random replies cut at random budgets: the pages are the reference's, and the bound check
    /// from head sizes answers as the whole-page encode does, with the limit one under, at, and
    /// one over the exact total, and with the page limit just under and at the page count.
    @Test(arguments: [HydrangeaWireDialect.v1, .v2], 0..<8)
    func pagesAndTheBoundAnswerAsTheReferenceDoes(
        dialect: HydrangeaWireDialect, seed: Int
    ) throws {
        var rng = SeededGenerator(seed: UInt64(seed) &+ 700)
        let encoder = CBOREncoder(wireDialect: dialect)
        let reply = Self.randomReply(&rng, heads: Int.random(in: 0...120, using: &rng))
        let sizes: [Int?] = reply.heads.map { try? encoder.encode($0).count }
        let whole = try encoder.encode(reply).count
        for budget in [whole / 6 + 1, whole / 3 + 1, whole / 2 + 1, whole + 1] {
            let expected = Self.referencePages(reply, budget: budget, wireDialect: dialect)
            let pages = ConnectionHandler.hydrangeaHeadsPages(
                reply, budget: budget, wireDialect: dialect, headSizes: sizes, tally: nil)
            #expect(pages == expected)
            #expect(ConnectionHandler.hydrangeaHeadsPages(
                reply, budget: budget, wireDialect: dialect) == expected)
            guard pages.count > 1 else { continue }
            let total = try pages.reduce(0) { $0 + (try encoder.encode($1).count) }
            for maxBytes in [total - 1, total, total + 1, 0] {
                for maxPages in [pages.count - 1, pages.count, 64] {
                    let want = Self.referenceExceedsBound(
                        pages, wireDialect: dialect, maxPages: maxPages, maxBytes: maxBytes)
                    let got = ConnectionHandler.exceedsHydrangeaHeadsBound(
                        pages, headSizes: sizes, wireDialect: dialect,
                        maxPages: maxPages, maxBytes: maxBytes)
                    #expect(got == want, "pages \(pages.count) bytes \(total) limit \(maxBytes)/\(maxPages)")
                    #expect(
                        ConnectionHandler.exceedsHydrangeaHeadsBound(
                            pages, wireDialect: dialect, maxPages: maxPages, maxBytes: maxBytes)
                            == want)
                }
            }
        }
    }

    // MARK: A live connection

    /// Every event the client saw, in order.
    private actor PushLog {
        private(set) var events: [SyncClient.Event] = []
        func consume(_ stream: AsyncStream<SyncClient.Event>) {
            Task { [weak self] in
                for await event in stream { await self?.append(event) }
            }
        }
        private func append(_ event: SyncClient.Event) { events.append(event) }
    }

    private struct Live: Sendable {
        let host: SyncHost
        let client: SyncClient
        let log: PushLog
        let handler: ConnectionHandler

        func stop() async {
            await client.disconnect()
            await handler.close()
            await host.stop()
        }
    }

    private static func connect(byteStrings: Bool) async throws -> Live {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let bridge = FakeSyncBridge(sessions: [])
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        try await host.start(listener: ManualListener())
        let payload = await host.beginPairing()
        let (clientChannel, serverChannel) = MemoryChannel.pair(transport: .lan)
        let handler = ConnectionHandler(
            connection: serverChannel, bridge: bridge, identity: identity, store: store,
            host: host)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientChannel, identity: DeviceIdentity(),
            hostStaticKey: payload.hostStaticKey, mode: .pair(secret: payload.pairingSecret),
            deviceID: "encode-count-1", deviceLabel: "Encode Count",
            clientCaps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true,
                canPageHydrangeaHeads: true, canReceiveByteStrings: byteStrings))
        let log = PushLog()
        await log.consume(client.start())
        let live = Live(host: host, client: client, log: log, handler: handler)
        let ready = await poll(timeout: .seconds(10)) {
            await log.events.filter { if case .ready = $0 { true } else { false } }
        }
        guard !ready.isEmpty else {
            await live.stop()
            throw LiveError.neverReady
        }
        return live
    }

    private enum LiveError: Error { case neverReady }

    /// A live connection that is stopped however `body` ends (a failed `#require` included).
    private static func withLive<T>(
        byteStrings: Bool, _ body: (Live) async throws -> T
    ) async throws -> T {
        let live = try await connect(byteStrings: byteStrings)
        do {
            let result = try await body(live)
            await live.stop()
            return result
        } catch {
            await live.stop()
            throw error
        }
    }

    /// The dialect a connection made by `connect` speaks.
    private static var liveDialect: HydrangeaWireDialect {
        HydrangeaWireDialect(rawValue: SyncProtocol.defaultOutboundVersion) ?? .v1
    }

    private static func advanced(_ index: Int, idBytes: Int) -> HostMsg {
        .hydrangeaHeadAdvanced(HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: uuid(seed: index), stream: .history, sessionID: "s\(index)"),
            manifestID: String(repeating: "m", count: idBytes), ownerGeneration: 1,
            snapshotSeq: UInt64(index)))
    }

    private static func pushedHeads(in events: [SyncClient.Event]) -> [HydrangeaHead] {
        events.compactMap { event in
            if case .hydrangeaHeadAdvanced(let head) = event { head } else { nil }
        }
    }

    /// What an unsolicited push costs in encoder calls, with the bytes it delivers unchanged:
    /// before, a small push was encoded twice (size, seal) and one over the small-push line
    /// three times (size, the cap's own size, seal). For a client without byte strings it is now
    /// one call either way. A client with them is sealed a different encoding than the one the
    /// cap is charged at, which must stay as it was, so it is two.
    @Test(arguments: [false, true])
    func anUnsolicitedPushIsEncodedOnce(byteStrings: Bool) async throws {
        try await Self.withLive(byteStrings: byteStrings) { live in
            let expectedCalls = byteStrings ? 2 : 1
            var sent: [HydrangeaHead] = []
            for (index, idBytes) in [10, 20_000].enumerated() {  // under and over the small-push line
                let message = Self.advanced(index, idBytes: idBytes)
                if case .hydrangeaHeadAdvanced(let head) = message { sent.append(head) }
                let before = await live.handler.encodeCalls
                await live.handler.sendUnsolicited(message)
                let after = await live.handler.encodeCalls
                #expect(
                    after - before == expectedCalls,
                    "\(idBytes)-byte push, byteStrings \(byteStrings)")
            }
            let received = await poll(timeout: .seconds(10)) {
                let heads = Self.pushedHeads(in: await live.log.events)
                return heads.count == 2 ? heads : []
            }
            #expect(received == sent)
        }
    }

    @Test func theCapChargeIsTheEncodedSizeAndTheReusedBytesAreThoseBytes() async throws {
        for byteStrings in [false, true] {
            try await Self.withLive(byteStrings: byteStrings) { live in
                let message = Self.advanced(1, idBytes: 500)
                let measured = await live.handler.measureConnectPush(message)
                let fresh = try CBOREncoder(wireDialect: Self.liveDialect).encode(message)
                #expect(measured.size == fresh.count)
                // Reused only when it is exactly what would be sealed.
                #expect(measured.encoded == (byteStrings ? nil : fresh))
            }
        }
    }

    @Test(arguments: [false, true])
    func aPagedHeadsReplyIsEncodedOncePerPageAndPagesAreUnchanged(byteStrings: Bool) async throws {
        try await Self.withLive(byteStrings: byteStrings) { live in
            try await Self.pagedHeadsReplyIsEncodedOncePerPage(live)
        }
    }

    private static func pagedHeadsReplyIsEncodedOncePerPage(_ live: Live) async throws {
        var rng = SeededGenerator(seed: 42)
        let padding = String(repeating: "p", count: 1_000)
        let heads = (0..<4_500).map { index in
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: Self.uuid(seed: index), stream: .history, sessionID: "s\(index)"),
                manifestID: "\(index)-\(padding)", ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1))
        }
        let reply = HydrangeaHeadsReply(
            requestID: "paged", heads: heads, appliedProjectPins: [Self.randomPin(&rng)])
        let expected = Self.referencePages(
            reply, budget: ConnectionHandler.hydrangeaHeadsPageBudget,
            wireDialect: Self.liveDialect)
        #expect(expected.count >= 5)

        let before = await live.handler.encodeCalls
        await live.handler.sendHydrangeaHeads(reply, projectUUID: nil)
        let received = await poll(timeout: .seconds(30)) {
            let pages: [HydrangeaHeadsReply] = await live.log.events.compactMap { event in
                if case .hydrangeaHeads(let page) = event { page } else { nil }
            }
            return pages.last?.isLastPage == true ? pages : []
        }
        let after = await live.handler.encodeCalls

        #expect(received == expected)
        // One encode for the whole reply (to decide it needs cutting), one per head (the split,
        // whose sizes the bound check reuses), one per pin, one bare page per page for the bound
        // check, and one seal per page. The bound check no longer encodes the pages whole.
        let pageCount = expected.count
        #expect(after - before == 1 + heads.count + 1 + pageCount + pageCount)
    }

    /// The bound's answer at its edge is the whole-page-encode answer, end to end: a limit at the
    /// exact encoded total lets the pages through, one under refuses.
    @Test func theHostBoundIsExactAtTheEdgeOfTheEncodedTotal() async throws {
        let padding = String(repeating: "p", count: 1_000)
        let heads = (0..<2_500).map { index in
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: Self.uuid(seed: index), stream: .history, sessionID: "s\(index)"),
                manifestID: "\(index)-\(padding)", ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1))
        }
        let reply = HydrangeaHeadsReply(requestID: "edge", heads: heads)
        let pages = Self.referencePages(
            reply, budget: ConnectionHandler.hydrangeaHeadsPageBudget,
            wireDialect: Self.liveDialect)
        #expect(pages.count > 1)
        let encoder = CBOREncoder(wireDialect: Self.liveDialect)
        let total = try pages.reduce(0) { $0 + (try encoder.encode($1).count) }

        try await Self.withLive(byteStrings: false) { live in
            await live.handler.setHydrangeaHeadsBound(pages: 64, bytes: total - 1)
            await live.handler.sendHydrangeaHeads(reply, projectUUID: nil)
            #expect(await live.handler.headsOverBoundLogCount == 1)
            #expect(await live.handler.hydrangeaHeadsPagingRequestIDs.isEmpty)

            await live.handler.setHydrangeaHeadsBound(pages: 64, bytes: total)
            await live.handler.sendHydrangeaHeads(reply, projectUUID: nil)
            let received = await poll(timeout: .seconds(30)) {
                let pages: [HydrangeaHeadsReply] = await live.log.events.compactMap { event in
                    if case .hydrangeaHeads(let page) = event { page } else { nil }
                }
                return pages.last?.isLastPage == true ? pages : []
            }
            #expect(received == pages)
        }
    }
}

/// A reproducible generator, so a failing seed can be replayed.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x1234_5678 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
