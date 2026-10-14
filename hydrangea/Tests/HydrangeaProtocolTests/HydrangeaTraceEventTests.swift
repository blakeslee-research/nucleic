import Foundation
import Testing

@testable import HydrangeaProtocol

/// The trace model's codec rules (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1.3) beyond the
/// byte pins in `HydrangeaTraceFixtureTests`.
@Suite struct HydrangeaTraceEventTests {
    @Test func everyBodyAndAttributionRoundTrips() throws {
        for entry in HydrangeaTraceFixtureTests.bodies {
            for event in HydrangeaTraceFixtureTests.events(for: entry) {
                let data = try event.encodedLine()
                #expect(try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: data) == event)
                // Body fields sit under `body`, never beside the header's.
                let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                #expect(Set(object.map { Array($0.keys) } ?? []) == [
                    "seq", "generation", "atMs", "sessionID", "attribution", "body",
                ])
            }
        }
    }

    @Test func nilOptionalsAreOmitted() throws {
        let entry = HydrangeaTraceFixtureTests.bodies[0]
        let minimal = HydrangeaTraceFixtureTests.events(for: entry)[1]
        let text = String(decoding: try minimal.encodedLine(), as: UTF8.self)
        #expect(!text.contains("null"))
        #expect(!text.contains("verdict") && !text.contains("subject") && !text.contains("process"))
        #expect(text.contains(#""coverage":{}"#))
    }

    @Test func aNewerTraceFormatIsRefused() throws {
        let entry = HydrangeaTraceFixtureTests.bodies[0]
        let event = HydrangeaTraceFixtureTests.events(for: entry)[1]
        let header = HydrangeaTraceSegmentHeader(
            traceFormat: HydrangeaTraceFormat.current + 1, sessionID: event.sessionID, generation: 1,
            firstSeq: 1, lastSeq: 1, throughMs: 0, producer: "h", turns: nil, steps: [])
        let segment = try HydrangeaTraceSegment(header: header, events: [event]).encoded()
        #expect(throws: HydrangeaTraceFormatError.newerFormat(HydrangeaTraceFormat.current + 1)) {
            try HydrangeaTraceSegment.decode(segment)
        }
        let tail = try ProtocolJSON.encode(HydrangeaTraceTail(
            traceFormat: HydrangeaTraceFormat.current + 1, sessionID: event.sessionID, generation: 1,
            events: [event], liveThroughMs: 5))
        #expect(throws: HydrangeaTraceFormatError.self) {
            try ProtocolJSON.decode(HydrangeaTraceTail.self, from: tail)
        }
        let current = try HydrangeaTraceSegment(
            header: .describing([event], sessionID: event.sessionID, generation: 1, producer: "h"),
            events: [event])
        #expect(try HydrangeaTraceSegment.decode(current.encoded()) == current)
    }

    @Test func aMalformedLineIsReportedByNumber() {
        let bad = Data(#"{"traceFormat":1,"sessionID":"s","generation":1,"firstSeq":1,"lastSeq":1,"throughMs":0,"producer":"h","steps":[]}"#.utf8)
            + Data("\n{not json}\n".utf8)
        #expect(throws: HydrangeaTraceFormatError.malformed(line: 2)) {
            try HydrangeaTraceSegment.decode(bad)
        }
    }

    @Test func theHeaderDescribesItsEvents() {
        let events = HydrangeaTraceFixtureTests.segments[1].segment.events
        let header = HydrangeaTraceSegmentHeader.describing(
            events, sessionID: HydrangeaTraceFixtureTests.session, generation: 2, producer: "h")
        #expect(header.firstSeq == 1 && header.lastSeq == UInt64(events.count))
        #expect(header.turns == .init(first: 3, last: 3))
        #expect(header.steps == [.init(turn: 3, index: 1), .init(turn: 3, index: 2)])
    }

    @Test func coverageLevelsDeriveFromFacets() {
        #expect(HydrangeaTraceCoverage.containerWithShell.level == .full)
        #expect(HydrangeaTraceCoverage([.processExec, .fileWrites, .network]).level == .kernelOnly)
        #expect(HydrangeaTraceCoverage.shellOnly.level == .shellOnly)
        #expect(HydrangeaTraceCoverage([.shellCommands, .processExec, .fileWrites]).level == .partial)
        #expect(HydrangeaTraceCoverage.none.level == .none)
        #expect(HydrangeaTraceCoverage.unknown.level == .unknown)
        #expect(HydrangeaTraceCoverage.containerWithShell.intersection(.shellOnly) == .shellOnly)
        #expect(HydrangeaTraceCoverage.containerWithShell.intersection(.unknown) == .unknown)
    }

    @Test func cursorsOrderByGenerationThenSeq() {
        let a = HydrangeaTraceCursor(generation: 1, seq: 900)
        let b = HydrangeaTraceCursor(generation: 2, seq: 1)
        #expect(a < b)
        #expect(HydrangeaTraceCursor(generation: 2, seq: 2) > b)
    }

    @Test func theFrozenSpellings() {
        #expect(HydrangeaStreamKind.trace.rawValue == "trace")
        #expect(HydrangeaPayloadKind.traceSegment.rawValue == "traceSegment")
        #expect(HydrangeaTraceBody.Kind.allCases.map(\.rawValue) == [
            "agentStep", "shellCommand", "shellActivity", "processExec", "fileWrite",
            "networkConnect", "credentialRead", "environment", "gap", "nameResolution",
        ])
        #expect(HydrangeaTraceFormat.current == 1)
    }
}
