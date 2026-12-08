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

    // MARK: Reducing it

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

    // MARK: On the display path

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

    static func rawEvent(_ seq: UInt64, _ native: JSONValue) -> AgentEvent { event(seq, .raw(Raw(native: native))) }

    static func errorEvent(_ seq: UInt64, _ native: JSONValue?, message: String = "tool failed") -> AgentEvent {
        event(seq, .error(AgentError(recoverable: true, message: message, native: native)))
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

}
