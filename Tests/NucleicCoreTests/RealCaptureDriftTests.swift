import Foundation
import HydrangeaPluginClaude
import Testing

@testable import NucleicCore

/// Decodes the real captured native streams committed under fixtures/claude/
/// (recorded by the M0 spike on 2026-06-12, claude 2.1.167). Re-recording on a
/// CLI upgrade and diffing against these is the drift report (OBSERVABILITY B.9);
/// a new native shape failing `knownRawTypes` here is the same signal
/// `unknown_events_total` raises in the app.
@Suite struct RealCaptureDriftTests {
    static let pinnedVersion = "2.1.167"

    /// Native shapes claude 2.1.167 emits that the protocol intentionally
    /// passes through as .raw (not yet modeled).
    static let knownRawTypes: Set<String> = [
        "system/status",
        "system/post_turn_summary",
        "user",  // echo of our own stdin user message
    ]

    static var fixturesRoot: URL {
        // Tests/NucleicCoreTests/RealCaptureDriftTests.swift → repo root → fixtures/
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // NucleicCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("fixtures/claude/\(pinnedVersion)")
    }

    func decodeCapture(_ name: String) throws -> [ClaudeStreamDecoder.Decoded] {
        let url = Self.fixturesRoot.appendingPathComponent("\(name).ndjson")
        let data = try Data(contentsOf: url)
        let decoder = ClaudeStreamDecoder()
        return data.split(separator: 0x0A, omittingEmptySubsequences: true)
            .flatMap { decoder.decode(line: Data($0)) }
    }

    func assertNoUnknownDrift(_ decoded: [ClaudeStreamDecoder.Decoded]) {
        for event in decoded {
            if case .raw = event.kind {
                let type = event.nativeType ?? "<non-json>"
                #expect(
                    Self.knownRawTypes.contains(type),
                    "unmodeled native shape (CLI drift?): \(type)")
            }
        }
    }

    @Test func simpleTurnWithPartialStreaming() throws {
        let decoded = try decodeCapture("01-simple-turn-partial")
        assertNoUnknownDrift(decoded)
        let kinds = decoded.map(\.kind)

        guard case .sessionStarted(let started) = kinds.first else {
            Issue.record("expected sessionStarted first")
            return
        }
        #expect(!started.backendSessionID.isEmpty)
        #expect(!started.toolNames.isEmpty)

        let partials = kinds.filter {
            if case .assistantText(let chunk) = $0 { return chunk.isPartial }
            return false
        }
        #expect(!partials.isEmpty, "expected stream_event text deltas with --partial")

        let fullTexts = kinds.compactMap { kind -> TextChunk? in
            if case .assistantText(let chunk) = kind, !chunk.isPartial { return chunk }
            return nil
        }
        #expect(fullTexts.map(\.text).contains("M0 contract proven"))

        // A successful `result` decodes to a turn boundary; the terminal runFinished
        // is the adapter's, synthesized on process exit (not present in the raw capture).
        guard case .turnCompleted(let turn) = kinds.last else {
            Issue.record("expected turnCompleted last, got \(String(describing: kinds.last))")
            return
        }
        #expect(turn.stopReason == "end_turn")
        #expect(turn.usage?.costUSD != nil)
    }

}
