import Foundation
import Testing

@testable import HydrangeaProtocol

// The private-result marker (credential vault plan §6.2.4 P5, §8 item 6): what `VaultPrivateResult` recognises, what it
// reduces a marked result to, and that `HostMsg.boundingDisplayContent` (which `ConnectionHandler.outboundMessage` and
// hydrangead's `ControlCodec` call for every frame) applies it to a live `events` batch, a snapshot, a transcript chunk and
// a lane frame, and to nothing else.
//
// The detail in a marked result below (a handle, a label, an origin, an audit number) is a stand-in for what the tools put
// there; the tests check that none of it survives the reduction. No real secret is involved, and a failure names the path,
// never the content.

@Suite("Vault private result")
struct VaultPrivateResultTests {
    static let sid = SessionID(rawValue: "vault-session")
    static let at = Date(timeIntervalSince1970: 1)

    /// Strings that must never survive a reduction.
    static let detail = [
        "vh1_SENTINELHANDLE7f3a", "SENTINEL-LABEL-7f3a", "https://sentinel-origin-7f3a.example",
        "sentinel-user-hint-7f3a", "SENTINEL-FREE-TEXT-7f3a",
    ]

    /// A marked list result, as `credentials_list` writes it.
    static let markedList =
        "{\"private\":true,\"count\":1,\"credentials\":[{\"fillable\":true,\"grant\":\"standing\",\"handle\":\"vh1_SENTINELHANDLE7f3a\","
        + "\"kind\":\"webLogin\",\"label\":\"SENTINEL-LABEL-7f3a\",\"origins\":[\"https://sentinel-origin-7f3a.example\"],"
        + "\"usernameHint\":\"sentinel-user-hint-7f3a\"}],\"outcome\":\"listed\"}"

    /// A marked refusal, as `credentials_fill` writes it.
    static let markedRefusal =
        "{\"private\":true,\"auditID\":42,\"filled\":[],\"outcome\":\"refused\",\"reason\":\"originMismatch\",\"suspended\":true}"

    static let markedFilled =
        "{\"private\":true,\"auditID\":43,\"filled\":[\"password\"],\"outcome\":\"filled\"}"

    static func block(_ text: String) -> JSONValue {
        .object(["type": "text", "text": .string(text)])
    }

    static func blocks(_ text: String) -> JSONValue { .array([block(text)]) }

    static func result(_ content: JSONValue, id: String = "toolu_vault", isError: Bool = false) -> ToolResult {
        ToolResult(toolCallID: id, content: content, isError: isError)
    }

    static func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: nil, kind: kind)
    }

    static func text(_ seq: UInt64) -> AgentEvent {
        event(seq, .assistantText(TextChunk(messageID: "m\(seq)", text: "text \(seq)", isPartial: false)))
    }

    static func toolResultEvent(_ seq: UInt64, _ content: JSONValue, id: String = "toolu_vault", isError: Bool = false)
        -> AgentEvent
    {
        event(seq, .toolResult(result(content, id: id, isError: isError)))
    }

    /// seq 1..4: text, a marked result, an ordinary result that merely mentions the marker later, text.
    static func sent() -> [AgentEvent] {
        [
            text(1),
            toolResultEvent(2, blocks(markedList), id: "toolu_marked"),
            toolResultEvent(
                3, blocks("note: {\"private\":true,\"outcome\":\"filled\"} is only mentioned here"),
                id: "toolu_plain"),
            text(4),
        ]
    }

    /// What a receiver gets for `sent()`.
    static func received() -> [AgentEvent] {
        [
            text(1),
            toolResultEvent(
                2, blocks("{\"private\":true,\"outcome\":\"listed\",\"count\":1}"), id: "toolu_marked"),
            sent()[2],
            text(4),
        ]
    }

    /// Every string of `events`' JSON, to scan for what a reduction must not leave.
    static func json(_ events: [AgentEvent]) throws -> String {
        let data = try JSONEncoder().encode(events)
        return String(decoding: data, as: UTF8.self)
    }

    static func leaks(_ events: [AgentEvent]) throws -> [String] {
        let text = try json(events)
        return detail.filter { text.contains($0) }
    }

    // MARK: Recognising a marked result

    @Test("a text that starts with the marker is marked, as a string and as a content block")
    func startsWithTheMarker() {
        #expect(VaultPrivateResult.isMarked(.string(Self.markedList)))
        #expect(VaultPrivateResult.isMarked(Self.blocks(Self.markedList)))
        #expect(VaultPrivateResult.isMarked(.array([Self.block("ignored"), Self.block(Self.markedRefusal)])))
        // A block without a `type` is read as text, as the agent CLIs' own shapes vary.
        #expect(VaultPrivateResult.isMarked(.array([.object(["text": .string(Self.markedFilled)])])))
        #expect(VaultPrivateResult.prefix == "{\"private\":true,")
    }

    @Test("a result that merely contains the marker text is not marked")
    func containsTheMarkerDeeper() {
        let inside = "see {\"private\":true,\"outcome\":\"filled\"}"
        #expect(!VaultPrivateResult.isMarked(.string(inside)))
        #expect(!VaultPrivateResult.isMarked(Self.blocks(inside)))
        // Not first: a leading space, a leading newline and another key first all break the prefix.
        #expect(!VaultPrivateResult.isMarked(.string(" " + Self.markedFilled)))
        #expect(!VaultPrivateResult.isMarked(.string("\n" + Self.markedFilled)))
        #expect(!VaultPrivateResult.isMarked(.string("{\"outcome\":\"filled\",\"private\":true,\"x\":1}")))
        // The marker as a nested value, not at the start of a text.
        #expect(!VaultPrivateResult.isMarked(.object(["text": .string("a"), "private": .bool(true)])))
        #expect(!VaultPrivateResult.isMarked(.array([.object(["private": .bool(true)])])))
        // Different spelling of the same JSON is not the byte prefix.
        #expect(!VaultPrivateResult.isMarked(.string("{ \"private\": true, \"outcome\": \"filled\"}")))
        #expect(!VaultPrivateResult.isMarked(.string("{\"private\":false,\"outcome\":\"filled\"}")))
        #expect(!VaultPrivateResult.isMarked(.string("{\"private\":true}")))
    }

    @Test("content that holds no string starting with the marker is never marked and never parsed")
    func notText() {
        for content: JSONValue in [
            .null, .bool(true), .number(1), .array([]), .object([:]), .string(""),
            .array([.object(["type": "text", "text": .number(1)])]),
            .object(["private": .bool(true), "outcome": "filled"]),  // a parsed key is not the marker
            .object(["content": .array([Self.block("ordinary"), .object(["type": "image", "data": "abc"])])]),
        ] {
            #expect(!VaultPrivateResult.isMarked(content))
            #expect(VaultPrivateResult.reduced(Self.result(content)) == nil)
            #expect(VaultPrivateResult.reducedNative(content) == nil)
        }
    }

    // MARK: The honoured shapes (a tool's own result text) and the ignored ones

    /// The MCP tool-result object shapes (an object with a `content` list of blocks): honoured for a result, a raw event's
    /// native payload and an error's native payload alike. Index 0 reduces to a `listed` outcome with a count.
    static let objectShapes: [(String, JSONValue)] = [
        ("an MCP result object", .object(["content": Self.blocks(markedList), "isError": .bool(false)])),
        (
            "an MCP result object, the marked block after another and next to structured content",
            .object([
                "content": .array([Self.block("ordinary"), Self.block(markedList)]),
                "structuredContent": .object(["note": "SENTINEL-FREE-TEXT-7f3a"]), "isError": .bool(false),
            ])
        ),
        ("an MCP result object with an untyped block", .object(["content": .array([.object(["text": .string(markedList)])])])),
    ]

    /// The shapes honoured for a tool result's content and not as a raw or error payload: a list of blocks.
    static let listShapes: [(String, JSONValue)] = [
        ("a list of text blocks", Self.blocks(markedList)),
        ("a list whose second block is the marked one", .array([Self.block("ignored"), Self.block(markedList)])),
        ("an untyped block", .array([.object(["text": .string(markedList)])])),
    ]

    @Test("a marker in a tool's own text (string, text block, MCP result's text block) marks the value")
    func markedInHonouredShapes() {
        let string: [(String, JSONValue)] = [("a string", .string(Self.markedList))]
        for (name, content) in Self.objectShapes + Self.listShapes + string {
            #expect(VaultPrivateResult.isMarked(content), "\(name)")
        }
    }

    @Test("a result whose content is an MCP object or a block list is reduced to one marked text block")
    func objectContentIsReduced() throws {
        for (name, content) in Self.objectShapes + Self.listShapes {
            let reduced = try #require(VaultPrivateResult.reduced(Self.result(content, id: "toolu_o")), "\(name)")
            #expect(reduced.toolCallID == "toolu_o", "\(name)")
            guard case .array(let blocks) = reduced.content, blocks.count == 1,
                case .object(let block) = blocks[0], case .string(let text)? = block["text"]
            else { Issue.record("\(name): not one text block"); continue }
            #expect(text.hasPrefix("{\"private\":true"), "\(name)")
            #expect(text.utf8.count < 100, "\(name)")
            // Stable: the reduction is a marked (or bare) text block, and reducing it again changes nothing.
            #expect(VaultPrivateResult.reduced(reduced) == nil || VaultPrivateResult.reduced(reduced) == reduced, "\(name)")
        }
        let list = try #require(VaultPrivateResult.reduced(Self.result(Self.objectShapes[0].1)))
        #expect(list.content == Self.blocks("{\"private\":true,\"outcome\":\"listed\",\"count\":1}"))
    }

    @Test("the marker deeper inside a string that does not start with it is not marked, in any shape")
    func deeperInAStringIsNotMarked() {
        let deeper = "note: " + Self.markedFilled
        for content: JSONValue in [
            .object(["content": Self.blocks(deeper)]), .array([.string(deeper)]),
            .object(["a": .object(["b": .string(" " + Self.markedFilled)])]),
        ] {
            #expect(!VaultPrivateResult.isMarked(content))
            #expect(VaultPrivateResult.reducedNative(content) == nil)
        }
    }

    @Test("a native payload with a marked string reduces to one marked string, and again changes nothing")
    func nativeReduction() throws {
        for (name, content) in Self.objectShapes {
            let once = try #require(VaultPrivateResult.reducedNative(content), "\(name)")
            guard case .string(let text) = once else { Issue.record("\(name): not a string"); continue }
            #expect(text.hasPrefix("{\"private\":true"), "\(name)")
            let twice = VaultPrivateResult.reducedNative(once)
            #expect(twice == nil || twice == once, "\(name)")
        }
        let once = try #require(VaultPrivateResult.reducedNative(Self.objectShapes[0].1))
        #expect(once == .string("{\"private\":true,\"outcome\":\"listed\",\"count\":1}"))
        #expect(VaultPrivateResult.reducedNative(once) == once)
    }

    @Test("an error with a marked native payload or message is reduced, keeping recoverable, and again changes nothing")
    func errorReduction() throws {
        let inNative = AgentError(recoverable: true, message: "tool failed", native: Self.objectShapes[0].1)
        let reduced = try #require(VaultPrivateResult.reduced(inNative))
        #expect(reduced.recoverable)
        #expect(reduced.message == "{\"private\":true,\"outcome\":\"listed\",\"count\":1}")
        #expect(reduced.native == .string("{\"private\":true,\"outcome\":\"listed\",\"count\":1}"))
        #expect(VaultPrivateResult.reduced(reduced) == reduced)

        let inMessage = AgentError(recoverable: false, message: Self.markedRefusal, native: nil)
        let fromMessage = try #require(VaultPrivateResult.reduced(inMessage))
        #expect(!fromMessage.recoverable)
        #expect(fromMessage.message == "{\"private\":true,\"outcome\":\"refused\",\"reason\":\"originMismatch\"}")
        #expect(fromMessage.native == nil)

        #expect(VaultPrivateResult.reduced(AgentError(recoverable: true, message: "plain", native: ["k": "v"])) == nil)
        #expect(VaultPrivateResult.reduced(AgentError(recoverable: true, message: "see " + Self.markedFilled)) == nil)
    }

    @Test("a deeply nested payload with a marked string far down is not marked, and is not walked")
    func deepPayloadIsNotMarked() {
        var deep: JSONValue = .string(Self.markedFilled)
        for _ in 0..<2000 { deep = .array([deep]) }
        #expect(!VaultPrivateResult.isMarked(deep))
        #expect(VaultPrivateResult.reducedNative(deep) == nil)
        #expect(VaultPrivateResult.reduced(Self.result(deep)) == nil)
        // Freed one level at a time: releasing a 2,000-level value in one go recurses once per level and overflows the
        // test thread's stack.
        while case .array(let items) = deep, let inner = items.first { deep = inner }
    }

    // MARK: Reducing it

    @Test("a marked list reduces to its outcome and count, keeping the call ID and the error flag")
    func reducesAList() throws {
        let reduced = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(Self.markedList), id: "toolu_1")))
        #expect(reduced.toolCallID == "toolu_1")
        #expect(reduced.isError == false)
        #expect(reduced.content == Self.blocks("{\"private\":true,\"outcome\":\"listed\",\"count\":1}"))
    }

    @Test("a marked refusal reduces to its outcome and reason code, and a marked fill to its outcome")
    func reducesAnOutcome() throws {
        let refusal = try #require(VaultPrivateResult.reduced(
            Self.result(Self.blocks(Self.markedRefusal), id: "toolu_2", isError: true)))
        #expect(refusal.isError == true)
        #expect(refusal.toolCallID == "toolu_2")
        #expect(refusal.content == Self.blocks("{\"private\":true,\"outcome\":\"refused\",\"reason\":\"originMismatch\"}"))

        let filled = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(Self.markedFilled))))
        #expect(filled.content == Self.blocks("{\"private\":true,\"outcome\":\"filled\"}"))
    }

    @Test("a string result stays a string, and other blocks of a marked result are dropped")
    func keepsTheShape() throws {
        let asString = try #require(VaultPrivateResult.reduced(Self.result(.string(Self.markedFilled))))
        #expect(asString.content == .string("{\"private\":true,\"outcome\":\"filled\"}"))

        let several = JSONValue.array([
            Self.block(Self.markedFilled), Self.block("SENTINEL-FREE-TEXT-7f3a"),
            .object(["type": "image", "data": "SENTINEL-FREE-TEXT-7f3a"]),
        ])
        let reduced = try #require(VaultPrivateResult.reduced(Self.result(several)))
        #expect(reduced.content == Self.blocks("{\"private\":true,\"outcome\":\"filled\"}"))
    }

    @Test("the reduction is itself marked, and reducing it again changes nothing")
    func reducingTwiceIsStable() throws {
        let once = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(Self.markedList))))
        #expect(VaultPrivateResult.isMarked(once.content))
        #expect(VaultPrivateResult.reduced(once) == once)
    }

    @Test("a marked object over 16 KiB reduces to the bare marker")
    func oversizeReducesToBare() throws {
        let big = "{\"private\":true,\"outcome\":\"filled\",\"pad\":\"" + String(repeating: "x", count: 17 * 1024) + "\"}"
        #expect(big.utf8.count > VaultPrivateResult.maximumObjectBytes)
        let reduced = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(big))))
        #expect(reduced.content == Self.blocks("{\"private\":true}"))
        // Exactly at the cap is still read.
        var atCap = "{\"private\":true,\"outcome\":\"filled\",\"pad\":\""
        let close = "\"}"
        atCap += String(repeating: "x", count: VaultPrivateResult.maximumObjectBytes - atCap.utf8.count - close.utf8.count)
        atCap += close
        #expect(atCap.utf8.count == VaultPrivateResult.maximumObjectBytes)
        let capped = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(atCap))))
        #expect(capped.content == Self.blocks("{\"private\":true,\"outcome\":\"filled\"}"))
    }

    @Test("malformed or odd marked text reduces to the bare marker, never to a crash or to its text")
    func malformedReducesToBare() throws {
        let bare = Self.blocks("{\"private\":true}")
        let cases = [
            "{\"private\":true,",  // truncated
            "{\"private\":true,\"outcome\":",  // truncated in a value
            "{\"private\":true,\"outcome\":\"filled\"} trailing SENTINEL-FREE-TEXT-7f3a",  // trailing text
            "{\"private\":true,\"outcome\":\"filled\"}{\"x\":1}",  // two objects
            "{\"private\":true,\"outcome\":\"filled\",\"outcome\":",  // truncated duplicate
            "{\"private\":true,}",  // trailing comma
            "{\"private\":true,\"outcome\":1}",  // not a string
            "{\"private\":true,\"outcome\":\"\"}",  // empty
            "{\"private\":true,\"outcome\":\"SENTINEL FREE TEXT 7f3a\"}",  // not an identifier
            "{\"private\":true,\"outcome\":\"" + String(repeating: "a", count: 65) + "\"}",  // too long
            "{\"private\":true,\"x\":1}",  // no outcome
            "{\"private\":true,\"outcome\":[\"filled\"]}",  // not a string
        ]
        for text in cases {
            #expect(text.hasPrefix(VaultPrivateResult.prefix))
            let reduced = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(text))), "\(text.count) bytes")
            #expect(reduced.content == bare, "\(text.count) bytes")
        }
        // A deeply nested marked object: parsed or refused, but in either case reduced, and carrying nothing.
        let deep = "{\"private\":true,\"outcome\":\"filled\",\"x\":" + String(repeating: "[", count: 8000)
            + String(repeating: "]", count: 8000) + "}"
        let reduced = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(deep))))
        #expect(reduced.content == bare || reduced.content == Self.blocks("{\"private\":true,\"outcome\":\"filled\"}"))
    }

    @Test("a forged marker carries only identifier-like outcome and reason and a small count")
    func forgedMarkerCarriesNoFreeText() throws {
        let forged =
            "{\"private\":true,\"count\":-1,\"outcome\":\"refused\",\"reason\":\"SENTINEL FREE TEXT 7f3a\","
            + "\"note\":\"SENTINEL-FREE-TEXT-7f3a\"}"
        let reduced = try #require(VaultPrivateResult.reduced(Self.result(Self.blocks(forged))))
        #expect(reduced.content == Self.blocks("{\"private\":true,\"outcome\":\"refused\"}"))

        let huge = "{\"private\":true,\"count\":99999999,\"outcome\":\"listed\"}"
        #expect(VaultPrivateResult.reduced(Self.result(Self.blocks(huge)))?.content
            == Self.blocks("{\"private\":true,\"outcome\":\"listed\"}"))
        let fractional = "{\"private\":true,\"count\":1.5,\"outcome\":\"listed\"}"
        #expect(VaultPrivateResult.reduced(Self.result(Self.blocks(fractional)))?.content
            == Self.blocks("{\"private\":true,\"outcome\":\"listed\"}"))
    }

    @Test("an unmarked result is not reduced")
    func unmarkedIsNil() {
        for text in ["ok", "{\"outcome\":\"filled\"}", "{\"private\":false,\"outcome\":\"filled\"}", ""] {
            #expect(VaultPrivateResult.reduced(Self.result(.string(text))) == nil)
            #expect(VaultPrivateResult.reduced(Self.result(Self.blocks(text))) == nil)
        }
    }

    // MARK: On the display path

    @Test("a live events batch: the marked result is reduced, every other event is byte-identical")
    func liveEvents() throws {
        let (message, report) = HostMsg.events(EventBatch(sessionID: Self.sid, events: Self.sent()))
            .boundingDisplayContent()
        guard case .events(let batch) = message else { Issue.record("not an events batch"); return }
        #expect(batch.sessionID == Self.sid)
        #expect(batch.events == Self.received())
        #expect(batch.events.map(\.seq) == [1, 2, 3, 4])
        #expect(report.reducedPrivateResults == 1)
        #expect(!report.isEmpty)
        #expect(report.replacedSubtrees == 0)
        #expect(try Self.leaks(batch.events).isEmpty, "live batch")
        // The unmarked neighbours are the same values, not rebuilt copies.
        #expect(batch.events[0] == Self.sent()[0] && batch.events[2] == Self.sent()[2] && batch.events[3] == Self.sent()[3])
    }

    @Test("a snapshot's recent events are reduced the same way")
    func snapshotEvents() throws {
        let summary = SessionSummary(
            sessionID: Self.sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode,
            status: .running, title: "vault", branch: "nucleic/vault", lastSeq: 4,
            diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), appFacets: nil)
        let snapshot = SessionSnapshot(
            summary: summary, recentEvents: Self.sent(), pendingApprovals: [], cursor: 4)
        let (message, report) = HostMsg.snapshot(snapshot).boundingDisplayContent()
        guard case .snapshot(let state) = message else { Issue.record("not a snapshot"); return }
        #expect(state.recentEvents == Self.received())
        #expect(state.cursor == 4)
        #expect(report.reducedPrivateResults == 1)
        #expect(try Self.leaks(state.recentEvents).isEmpty, "snapshot")
    }

    @Test("a transcript chunk is reduced the same way, keeping its request and batch")
    func transcriptChunkEvents() throws {
        let chunk = TranscriptChunk(requestID: "fetch-1", sessionID: Self.sid, batchIndex: 3, events: Self.sent())
        let (message, report) = HostMsg.transcriptChunk(chunk).boundingDisplayContent()
        guard case .transcriptChunk(let bounded) = message else { Issue.record("not a chunk"); return }
        #expect(bounded.requestID == "fetch-1")
        #expect(bounded.batchIndex == 3)
        #expect(bounded.events == Self.received())
        #expect(report.reducedPrivateResults == 1)
        #expect(try Self.leaks(bounded.events).isEmpty, "transcript chunk")
    }

    @Test("a lane frame's transcript events are reduced, and the rest of the frame is as it was")
    func laneFrameEvents() throws {
        let frame = LaneFrame(
            subject: .session(sessionID: Self.sid), epoch: 2, frameSeq: 9, events: Self.sent(),
            checkpointTranscriptSeq: 4)
        let (message, report) = HostMsg.laneFrame(frame).boundingDisplayContent()
        guard case .laneFrame(let bounded) = message else { Issue.record("not a lane frame"); return }
        #expect(bounded.events == Self.received())
        #expect(bounded.epoch == 2 && bounded.frameSeq == 9 && bounded.checkpointTranscriptSeq == 4)
        #expect(report.reducedPrivateResults == 1)
        #expect(try Self.leaks(bounded.events ?? []).isEmpty, "lane frame")
    }

    @Test("a batch with no marked result comes back as it went, with an empty report")
    func unmarkedBatchIsUntouched() {
        let events = [
            Self.text(1),
            Self.toolResultEvent(2, Self.blocks("ordinary output"), id: "toolu_a"),
            Self.toolResultEvent(3, .string("{\"private\":false}"), id: "toolu_b", isError: true),
            Self.toolResultEvent(4, Self.blocks("x {\"private\":true,\"outcome\":\"filled\"}"), id: "toolu_c"),
        ]
        let (message, report) = HostMsg.events(EventBatch(sessionID: Self.sid, events: events)).boundingDisplayContent()
        guard case .events(let batch) = message else { Issue.record("not an events batch"); return }
        #expect(batch.events == events)
        #expect(report.isEmpty)
        #expect(report.reducedPrivateResults == 0)
    }

    @Test("two marked results in one message are counted twice; an already reduced one is not counted")
    func countsEach() {
        let reducedAlready = Self.toolResultEvent(
            3, Self.blocks("{\"private\":true,\"outcome\":\"filled\"}"), id: "toolu_r")
        let events = [
            Self.toolResultEvent(1, Self.blocks(Self.markedFilled), id: "toolu_a"),
            Self.toolResultEvent(2, .string(Self.markedRefusal), id: "toolu_b", isError: true),
            reducedAlready,
        ]
        var report = DisplayContentReport()
        let bounded = AgentEvent.boundingDisplayContent(of: events, report: &report)
        #expect(report.reducedPrivateResults == 2)
        #expect(bounded?[2] == reducedAlready)
        #expect(bounded?.map(\.seq) == [1, 2, 3])
        if case .toolResult(let second)? = bounded?[1].kind {
            #expect(second.isError == true)
            #expect(second.toolCallID == "toolu_b")
        } else {
            Issue.record("no tool result")
        }
    }

    // MARK: Every carrier

    /// `events` as each of the four display carriers sends them: a live batch, a snapshot, a transcript chunk and a lane
    /// frame, with what each carrier's report counted.
    static func throughEveryCarrier(_ events: [AgentEvent]) -> [(String, [AgentEvent], DisplayContentReport)] {
        var out: [(String, [AgentEvent], DisplayContentReport)] = []
        let (live, liveReport) = HostMsg.events(EventBatch(sessionID: sid, events: events)).boundingDisplayContent()
        if case .events(let batch) = live { out.append(("live batch", batch.events, liveReport)) }

        let summary = SessionSummary(
            sessionID: sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode,
            status: .running, title: "vault", branch: "nucleic/vault", lastSeq: UInt64(events.count),
            diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), appFacets: nil)
        let (snap, snapReport) = HostMsg.snapshot(SessionSnapshot(
            summary: summary, recentEvents: events, pendingApprovals: [], cursor: UInt64(events.count)))
            .boundingDisplayContent()
        if case .snapshot(let state) = snap { out.append(("snapshot", state.recentEvents, snapReport)) }

        let (chunked, chunkReport) = HostMsg.transcriptChunk(
            TranscriptChunk(requestID: "fetch-1", sessionID: sid, batchIndex: 0, events: events))
            .boundingDisplayContent()
        if case .transcriptChunk(let chunk) = chunked { out.append(("transcript chunk", chunk.events, chunkReport)) }

        let (laned, laneReport) = HostMsg.laneFrame(LaneFrame(
            subject: .session(sessionID: sid), epoch: 2, frameSeq: 9, events: events,
            checkpointTranscriptSeq: UInt64(events.count))).boundingDisplayContent()
        if case .laneFrame(let frame) = laned, let reduced = frame.events { out.append(("lane frame", reduced, laneReport)) }
        return out
    }

    /// A raw or error payload that is, at its top level, an MCP result with a marked text block.
    static let nativeMarked: JSONValue = .object(["content": blocks(markedList), "isError": .bool(false)])

    static func rawEvent(_ seq: UInt64, _ native: JSONValue) -> AgentEvent { event(seq, .raw(Raw(native: native))) }

    static func errorEvent(_ seq: UInt64, _ native: JSONValue?, message: String = "tool failed") -> AgentEvent {
        event(seq, .error(AgentError(recoverable: true, message: message, native: native)))
    }

    @Test("a marked result as MCP object content, as a top-level raw payload and as an error payload is reduced in every carrier")
    func markedInObjectsRawAndErrorEverywhere() throws {
        let unmarkedObject: JSONValue = .object(["content": Self.blocks("ordinary output"), "isError": .bool(false)])
        let sent = [
            Self.text(1),
            Self.toolResultEvent(2, Self.objectShapes[0].1, id: "toolu_obj"),
            Self.rawEvent(3, Self.nativeMarked),
            Self.errorEvent(4, Self.nativeMarked),
            Self.toolResultEvent(5, unmarkedObject, id: "toolu_plain"),
            Self.rawEvent(6, ["type": "ordinary", "n": 1]),
            Self.errorEvent(7, ["detail": "ordinary"]),
        ]
        let reducedText = "{\"private\":true,\"outcome\":\"listed\",\"count\":1}"
        let carriers = Self.throughEveryCarrier(sent)
        #expect(carriers.map(\.0) == ["live batch", "snapshot", "transcript chunk", "lane frame"])
        for (name, events, report) in carriers {
            #expect(events.map(\.seq) == [1, 2, 3, 4, 5, 6, 7], "\(name)")
            #expect(report.reducedPrivateResults == 3, "\(name)")
            #expect(report.reducedPrivateCallInputs == 0, "\(name)")
            #expect(try Self.leaks(events).isEmpty, "\(name)")
            if case .toolResult(let result) = events[1].kind {
                #expect(result.toolCallID == "toolu_obj", "\(name)")
                #expect(result.content == Self.blocks(reducedText), "\(name)")
            } else { Issue.record("\(name): seq 2 is not a tool result") }
            if case .raw(let raw) = events[2].kind {
                #expect(raw.native == .string(reducedText), "\(name)")
            } else { Issue.record("\(name): seq 3 is not raw") }
            if case .error(let error) = events[3].kind {
                #expect(error.recoverable, "\(name)")
                #expect(error.message == reducedText, "\(name)")
                #expect(error.native == .string(reducedText), "\(name)")
            } else { Issue.record("\(name): seq 4 is not an error") }
            // Everything unmarked is the value that was sent.
            for index in [0, 4, 5, 6] { #expect(events[index] == sent[index], "\(name) seq \(index + 1)") }

            // Reducing what was reduced changes nothing and counts nothing.
            for (again, twice, twiceReport) in Self.throughEveryCarrier(events) {
                #expect(twice == events, "\(name) -> \(again)")
                #expect(twiceReport.reducedPrivateResults == 0, "\(name) -> \(again)")
            }
        }
    }

    @Test("an error or a raw payload whose marker is deeper in a string is untouched, and a bare reduction is stable")
    func rawAndErrorNeedTheMarkerFirst() {
        let deeper = Self.rawEvent(1, .object(["body": .string("x " + Self.markedFilled)]))
        let deeperError = Self.errorEvent(2, nil, message: "failed: " + Self.markedFilled)
        for (name, events, report) in Self.throughEveryCarrier([deeper, deeperError]) {
            #expect(events == [deeper, deeperError], "\(name)")
            #expect(report.isEmpty, "\(name)")
        }
        // A marked payload too large to read becomes the bare marker, which is not marked: stable and counted once.
        let big = "{\"private\":true,\"outcome\":\"filled\",\"pad\":\"" + String(repeating: "x", count: 17 * 1024) + "\"}"
        let raw = Self.rawEvent(1, .string(big))
        for (name, events, report) in Self.throughEveryCarrier([raw]) {
            #expect(report.reducedPrivateResults == 1, "\(name)")
            if case .raw(let reduced) = events[0].kind { #expect(reduced.native == .string("{\"private\":true}"), "\(name)") }
            for (_, twice, twiceReport) in Self.throughEveryCarrier(events) {
                #expect(twice == events, "\(name)")
                #expect(twiceReport.reducedPrivateResults == 0, "\(name)")
            }
        }
    }

    @Test("each honoured result shape is reduced in a live batch, a snapshot, a transcript chunk and a lane frame")
    func honouredShapesInEveryCarrier() throws {
        // (name, content sent, content a receiver gets). A string stays a string; every other shape becomes one text block.
        let listed = "{\"private\":true,\"outcome\":\"listed\",\"count\":1}"
        var shapes: [(String, JSONValue, JSONValue)] = [("a string", .string(Self.markedList), .string(listed))]
        for (name, content) in Self.listShapes + Self.objectShapes { shapes.append((name, content, Self.blocks(listed))) }
        let sent = shapes.enumerated().map { index, shape in
            Self.toolResultEvent(UInt64(index + 1), shape.1, id: "toolu_\(index)")
        }
        for (carrier, events, report) in Self.throughEveryCarrier(sent) {
            #expect(report.reducedPrivateResults == shapes.count, "\(carrier)")
            #expect(try Self.leaks(events).isEmpty, "\(carrier)")
            for (index, shape) in shapes.enumerated() {
                guard case .toolResult(let result) = events[index].kind else {
                    Issue.record("\(carrier) \(shape.0): not a tool result"); continue
                }
                #expect(result.toolCallID == "toolu_\(index)", "\(carrier) \(shape.0)")
                #expect(result.content == shape.2, "\(carrier) \(shape.0)")
            }
            for (again, twice, twiceReport) in Self.throughEveryCarrier(events) {
                #expect(twice == events, "\(carrier) -> \(again)")
                #expect(twiceReport.reducedPrivateResults == 0, "\(carrier) -> \(again)")
            }
        }
    }

    @Test("a marker anywhere else (nested data, a deep string, a title member, a raw or error payload below its top) is ignored")
    func ignoredShapesPassThroughUntouched() throws {
        let marked = Self.markedFilled
        let nonHonoured: [(String, JSONValue)] = [
            ("a string in a block's structured data",
             .array([.object(["type": "text", "text": "ordinary", "data": .object(["x": .string(marked)])])])),
            ("a string in a resource block", .array([.object(["type": "resource", "resource": .object(["text": .string(marked)])])])),
            ("a string in an MCP result's structured content",
             .object(["content": Self.blocks("ordinary"), "structuredContent": .object(["page": .object(["title": .string(marked)])])])),
            ("a string several levels down an object", .object(["a": .object(["b": .array([.object(["c": .string(marked)])])])])),
            ("a page-title-like member", .object(["title": .string(marked), "url": "https://page.example"])),
            ("a text member that is not a block of a content list", .object(["text": .string(marked), "content": Self.blocks("page")])),
            ("a block of another type", .array([.object(["type": "image", "text": .string(marked)])])),
            ("a bare string in a list", .array([.string(marked)])),
            ("a content member that is a string", .object(["content": .string(marked)])),
        ]
        var sent: [AgentEvent] = []
        var seq: UInt64 = 1
        for (_, content) in nonHonoured {
            sent.append(Self.toolResultEvent(seq, content, id: "toolu_\(seq)")); seq += 1
        }
        // Raw and error payloads: only the top level counts.
        let nestedRaw: [JSONValue] = [
            .object(["result": .object(["content": Self.blocks(marked)])]),
            .object(["message": .object(["content": .array([.object(["type": "tool_result", "content": Self.blocks(marked)])])])]),
            .object(["title": .string(marked)]),
            .array([Self.block(marked)]),
            .array([.string(marked)]),
        ]
        for native in nestedRaw {
            sent.append(Self.rawEvent(seq, native)); seq += 1
            sent.append(Self.errorEvent(seq, native)); seq += 1
        }
        // An error whose message merely contains the marker later in its text.
        sent.append(Self.errorEvent(seq, nil, message: "page said " + marked + " and failed")); seq += 1
        sent.append(Self.errorEvent(seq, ["detail": .string("x " + marked)], message: "tool failed")); seq += 1

        for (name, events, report) in Self.throughEveryCarrier(sent) {
            #expect(events == sent, "\(name)")
            #expect(report.isEmpty, "\(name)")
            #expect(report.reducedPrivateResults == 0, "\(name)")
        }
        for (name, content) in nonHonoured {
            #expect(!VaultPrivateResult.isMarked(content), "\(name)")
            #expect(VaultPrivateResult.reduced(Self.result(content)) == nil, "\(name)")
        }
        for native in nestedRaw { #expect(VaultPrivateResult.reducedNative(native) == nil) }
    }

    @Test("content from a page cannot blank another tool's object result: it is shown as it was")
    func pageContentCannotForgeAnOutcome() throws {
        let page = "{\"private\":true,\"outcome\":\"filled\",\"title\":\"SENTINEL-FREE-TEXT-7f3a\"}"
        let browserResult: JSONValue = .object([
            "content": Self.blocks("Clicked the link"),
            "structuredContent": .object(["nodes": .array([.object(["text": .string(page)])]), "title": .string(page)]),
            "isError": .bool(false),
        ])
        let sent = [Self.toolResultEvent(1, browserResult, id: "toolu_browser")]
        for (name, events, report) in Self.throughEveryCarrier(sent) {
            #expect(events == sent, "\(name)")
            #expect(report.reducedPrivateResults == 0, "\(name)")
        }
    }

    // MARK: The vault tools' call input

    /// Every spelling of the three tools' names the display path matches: bare, and behind a tool endpoint's server name
    /// (`mcp__<serverName>__<tool>`, `ToolServerIdentity.qualifiedName`), whatever the server is called.
    static let vaultNames = [
        "credentials_list", "credentials_fill", "credentials_request_operator",
        "mcp__hydrangea__credentials_list", "mcp__hydrangea__credentials_fill",
        "mcp__hydrangea__credentials_request_operator", "mcp__my_server_1__credentials_fill",
        "mcp__nucleic__credentials_request_operator",
    ]

    static let callInput: JSONValue = [
        "handle": "vh1_SENTINELHANDLE7f3a", "target": ["workspace": "w1", "ref": "SENTINEL-LABEL-7f3a"],
        "origin": "https://sentinel-origin-7f3a.example", "reason": "SENTINEL-FREE-TEXT-7f3a",
    ]

    @Test("the call input of the three vault tools is reduced to nothing in every carrier, under each name form")
    func vaultCallInputsAreReduced() throws {
        var sent: [AgentEvent] = []
        var seq: UInt64 = 1
        for name in Self.vaultNames {
            let call = ToolCall(toolCallID: "toolu_\(seq)", name: name, input: Self.callInput, parentToolCallID: "parent_1")
            sent.append(Self.event(seq, .toolCallStarted(call))); seq += 1
            sent.append(Self.event(seq, .toolCallCompleted(call))); seq += 1
        }
        for (name, events, report) in Self.throughEveryCarrier(sent) {
            #expect(events.count == sent.count, "\(name)")
            #expect(report.reducedPrivateCallInputs == sent.count, "\(name)")
            #expect(report.reducedPrivateResults == 0, "\(name)")
            #expect(!report.isEmpty, "\(name)")
            #expect(try Self.leaks(events).isEmpty, "\(name)")
            for (index, event) in events.enumerated() {
                let before = sent[index]
                #expect(event.seq == before.seq, "\(name)")
                switch (before.kind, event.kind) {
                case (.toolCallStarted(let original), .toolCallStarted(let reduced)),
                     (.toolCallCompleted(let original), .toolCallCompleted(let reduced)):
                    // The id, the name and the parent are kept; only the input is gone.
                    #expect(reduced.toolCallID == original.toolCallID, "\(name)")
                    #expect(reduced.name == original.name, "\(name)")
                    #expect(reduced.parentToolCallID == "parent_1", "\(name)")
                    #expect(reduced.input == .object([:]), "\(name) \(original.name)")
                default:
                    Issue.record("\(name): seq \(event.seq) changed kind")
                }
            }
            // Reducing again changes nothing and counts nothing.
            for (again, twice, twiceReport) in Self.throughEveryCarrier(events) {
                #expect(twice == events, "\(name) -> \(again)")
                #expect(twiceReport.reducedPrivateCallInputs == 0, "\(name) -> \(again)")
                #expect(twiceReport.isEmpty, "\(name) -> \(again)")
            }
        }
    }

    @Test("another tool's call input is untouched, including one that only resembles a vault tool's name")
    func otherCallInputsAreUntouched() {
        let others = [
            "Bash", "mcp__hydrangea__other_tool", "xcredentials_fill", "credentials_fill_all",
            "credentials_fill ", "my_credentials_list", "mcp__hydrangea__", "Credentials_Fill",
        ]
        var sent: [AgentEvent] = []
        for (index, name) in others.enumerated() {
            let call = ToolCall(
                toolCallID: "toolu_\(index)", name: name, input: ["command": "ls", "n": .number(Double(index))])
            sent.append(Self.event(UInt64(index * 2 + 1), .toolCallStarted(call)))
            sent.append(Self.event(UInt64(index * 2 + 2), .toolCallCompleted(call)))
        }
        for name in others { #expect(!VaultPrivateResult.isVaultToolName(name), "\(name)") }
        for (name, events, report) in Self.throughEveryCarrier(sent) {
            #expect(events == sent, "\(name)")
            #expect(report.isEmpty, "\(name)")
        }
    }

    @Test("a vault tool's call with no input is not counted, and the tool's result still is")
    func emptyVaultCallInputIsNotCounted() {
        let empty = ToolCall(toolCallID: "toolu_e", name: "credentials_list", input: [:])
        let events = [
            Self.event(1, .toolCallStarted(empty)),
            Self.toolResultEvent(2, Self.blocks(Self.markedList), id: "toolu_e"),
        ]
        var report = DisplayContentReport()
        let bounded = AgentEvent.boundingDisplayContent(of: events, report: &report)
        #expect(bounded?[0] == events[0])
        #expect(report.reducedPrivateCallInputs == 0)
        #expect(report.reducedPrivateResults == 1)
    }

    @Test("the tool name matcher takes the bare name and a server prefix, nothing else")
    func nameMatcher() {
        for name in Self.vaultNames { #expect(VaultPrivateResult.isVaultToolName(name), "\(name)") }
        #expect(VaultPrivateResult.isVaultToolName("server.credentials_fill"))
        #expect(VaultPrivateResult.isVaultToolName("server/credentials_list"))
        #expect(!VaultPrivateResult.isVaultToolName(""))
        #expect(!VaultPrivateResult.isVaultToolName("__credentials_fill_"))
        #expect(VaultPrivateResult.toolNames == ["credentials_list", "credentials_fill", "credentials_request_operator"])
    }

    @Test("a reduced result still has its deep content bounded as before")
    func boundingStillApplies() throws {
        // An unmarked deep result is bounded as it always was; the marker arm does not change that.
        var deep: JSONValue = "leaf"
        for _ in 0..<200 { deep = .object(["k": deep]) }
        var report = DisplayContentReport()
        let bounded = try #require(AgentEvent.boundingDisplayContent(
            of: [Self.toolResultEvent(1, deep)], report: &report))
        #expect(report.replacedSubtrees > 0)
        #expect(report.reducedPrivateResults == 0)
        #expect(bounded.count == 1)
    }
}
