import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Terminal view schema")
struct TerminalViewSchemaTests {
    @Test("params round-trip and clamp the size")
    func paramsClamp() {
        let params = TerminalViewParams(terminalID: "ab12cd34", new: nil, cols: 120, rows: 40, deflate: false)
        #expect(TerminalViewParams(json: params.json) == params)

        let huge = TerminalViewParams(cols: 100_000, rows: 100_000, deflate: false)
        let parsed = TerminalViewParams(json: huge.json)
        #expect(parsed?.cols == TerminalViewParams.colsRange.upperBound)
        #expect(parsed?.rows == TerminalViewParams.rowsRange.upperBound)
        let tiny = TerminalViewParams(cols: 0, rows: -3, deflate: false)
        #expect(TerminalViewParams(json: tiny.json)?.cols == TerminalViewParams.colsRange.lowerBound)
        #expect(TerminalViewParams(json: tiny.json)?.rows == TerminalViewParams.rowsRange.lowerBound)

        #expect(TerminalViewParams(json: .string("nope")) == nil)
    }

    @Test("every input survives encode and parse")
    func inputRoundTrip() {
        let inputs: [TerminalInput] = [
            .keys(Data("ls -la\r".utf8)), .reply(Data([0x1B, 0x5B, 0x3F, 0x36, 0x63])),
            .resize(cols: 132, rows: 50), .terminate,
        ]
        for input in inputs {
            let (body, blob) = input.encoded
            #expect(TerminalInput(body: body, blob: blob) == input)
        }
    }

    @Test("malformed inputs are refused and resizes clamp")
    func inputRejects() {
        #expect(TerminalInput(body: .object(["op": .string("keys")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("keys")]), blob: Data()) == nil)
        #expect(TerminalInput(body: .object(["op": .string("reply")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("resize")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("rm")]), blob: nil) == nil)
        #expect(TerminalInput(body: .null, blob: nil) == nil)
        let resize = TerminalInput(
            body: .object(["op": .string("resize"), "cols": .number(9999), "rows": .number(1)]),
            blob: nil)
        #expect(resize == .resize(
            cols: TerminalViewParams.colsRange.upperBound,
            rows: TerminalViewParams.rowsRange.lowerBound))
    }

    @Test("screen, output, state and rejection frames decode")
    func framesDecode() throws {
        let state = TerminalState(
            terminals: [
                TerminalSummary(id: "a", title: "zsh", isRunning: true),
                TerminalSummary(id: "b", title: "Terminal 2", isRunning: false),
            ],
            terminalID: "a", cols: 80, rows: 24, exitCode: nil, writable: true)
        #expect(state.attached?.title == "zsh")

        let screenBytes = Data(TerminalOutputRing.reset + Array("$ echo hi\r\nhi\r\n".utf8))
        for deflate in [false, true] {
            let packed = LiveViewBlobCodec.pack(
                bytes: screenBytes, kind: TerminalViewParams.screenKind, deflate: deflate)
            let body = TerminalViewFrame.screenBody(packed: packed.body, state: state)
            #expect(TerminalViewFrame(frame(.replace, body, packed.blob)) == .screen(state, screenBytes))
        }

        let output = Data("more\r\n".utf8)
        let packedOutput = LiveViewBlobCodec.pack(
            bytes: output, kind: TerminalViewParams.outputKind, deflate: true)
        #expect(TerminalViewFrame(frame(.append, packedOutput.body, packedOutput.blob)) == .output(output))

        #expect(TerminalViewFrame(frame(.event, state.json, nil)) == .state(state))

        let rejected: JSONValue = .object(["inputRejected": .number(4), "reason": .string("forbidden")])
        #expect(TerminalViewFrame(frame(.event, rejected, nil)) == .inputRejected(inputSeq: 4, reason: "forbidden"))

        // A screen without its state isn't one.
        let bare = LiveViewBlobCodec.pack(bytes: screenBytes, kind: TerminalViewParams.screenKind, deflate: false)
        #expect(TerminalViewFrame(frame(.replace, bare.body, bare.blob)) == .unknown)
    }

    @Test("the ring replays everything until it wraps")
    func ringBeforeWrap() {
        var ring = TerminalOutputRing(capacity: 64)
        ring.append(Array("hello ".utf8))
        ring.append(Data("world".utf8))
        #expect(!ring.wrapped)
        #expect(ring.replay() == Data(TerminalOutputRing.reset + Array("hello world".utf8)))
    }

    @Test("a wrapped ring keeps the newest bytes and replays from a line break")
    func ringWrap() {
        var ring = TerminalOutputRing(capacity: 16)
        ring.append(Array("line one\nline two\nline three\n".utf8))
        #expect(ring.wrapped)
        #expect(ring.count == 16)
        // The newest 16 bytes are "two\nline three\n"; replay drops the partial first line.
        #expect(ring.replay() == Data(TerminalOutputRing.reset + Array("line three\n".utf8)))

        // Wrapping a byte at a time lands in the same place as one big append.
        var slow = TerminalOutputRing(capacity: 16)
        for byte in "line one\nline two\nline three\n".utf8 { slow.append([byte]) }
        #expect(slow.replay() == ring.replay())
    }

    @Test("a wrapped ring with no line break skips a split UTF-8 character")
    func ringWrapUTF8() {
        var ring = TerminalOutputRing(capacity: 8)
        // "é" is C3 A9; these 10 bytes leave the ring starting on an A9.
        ring.append(Array("aéaéaéa".utf8))
        let replay = ring.replay().dropFirst(TerminalOutputRing.reset.count)
        #expect(Array(replay) == Array("aéaéa".utf8))
        #expect(replay.first.map { $0 & 0xC0 != 0x80 } == true)
        #expect(String(data: Data(replay), encoding: .utf8) != nil)
    }

    @Test("titles are found across chunk boundaries, with either terminator")
    func titleScanner() {
        var scanner = TerminalTitleScanner()
        #expect(scanner.scan(Array("prompt \u{1B}]0;vim ma".utf8)) == nil)
        #expect(scanner.scan(Array("in.swift\u{07}rest".utf8)) == "vim main.swift")
        #expect(scanner.scan(Array("\u{1B}]2;build\u{1B}".utf8)) == nil)
        #expect(scanner.scan(Array("\\".utf8)) == "build")
        // Other OSCs (a hyperlink, a cwd report) aren't titles.
        #expect(scanner.scan(Array("\u{1B}]8;;https://x\u{07}\u{1B}]7;file:///tmp\u{07}".utf8)) == nil)
        // The newest title in a chunk wins.
        #expect(scanner.scan(Array("\u{1B}]0;a\u{07}\u{1B}]0;b\u{07}".utf8)) == "b")
    }

    @Test("the facet lists terminals only when the host serves them")
    func facetHosting() {
        #expect(NucleicViewsFacet.hosting(vmScreen: false, terminal: true).serves(\.terminal))
        #expect(!NucleicViewsFacet.hosting(vmScreen: false, terminal: false).serves(\.terminal))
        #expect(NucleicViewsFacet.hosting(vmScreen: false, terminal: false).serves(\.files))
    }

    private func frame(_ mode: LiveViewFrameMode, _ body: JSONValue, _ blob: Data?) -> LiveViewFrame {
        LiveViewFrame(viewID: "v", seq: 1, epoch: "e", mode: mode, body: body, blob: blob)
    }
}
