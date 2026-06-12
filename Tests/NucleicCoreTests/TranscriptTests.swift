import Foundation
import Testing

@testable import NucleicCore

@Suite struct TranscriptTests {
    func makeEvent(seq: UInt64, kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "t-session"),
            seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode,
            nativeType: "assistant",
            kind: kind)
    }

    func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-\(UUID().uuidString)/transcript.jsonl")
    }

    @Test func appendReadRoundTrip() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"),
            backend: .claudeCode,
            worktree: "/tmp/wt",
            model: "claude-fable-5",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: header)

        let events: [AgentEvent.Kind] = [
            .sessionStarted(
                SessionStarted(backendSessionID: "native-1", model: "m", cwd: "/tmp/wt", toolNames: [])),
            .assistantText(TextChunk(messageID: "m1", text: "hi", isPartial: false)),
            .runFinished(RunFinished(outcome: .completed, finalText: "hi")),
        ]
        for kind in events {
            try await writer.append(makeEvent(seq: 0, kind: kind))
        }
        try await writer.close()

        let (readHeader, readEvents) = try TranscriptReader(url: url).read()
        #expect(readHeader == header)
        #expect(readEvents.map(\.kind) == events)
    }

    @Test func canonicalSeqIsAssignedAtAppendAndMonotonic() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: SessionID(rawValue: "t"), backend: .claudeCode, worktree: "/",
                createdAt: Date(timeIntervalSince1970: 0)))

        // Adapter seq is provisional and may collide (synthetic events) — the
        // writer is the authority (RUNTIME §2.1).
        let provisionalSeqs: [UInt64] = [7, 7, 3]
        var canonical: [UInt64] = []
        for provisional in provisionalSeqs {
            let appended = try await writer.append(
                makeEvent(
                    seq: provisional,
                    kind: .assistantText(TextChunk(messageID: "m", text: "x", isPartial: false))))
            canonical.append(appended.seq)
        }
        try await writer.close()
        #expect(canonical == [1, 2, 3])

        let (_, events) = try TranscriptReader(url: url).read()
        #expect(events.map(\.seq) == [1, 2, 3])
    }

    /// Replay invariant (OBSERVABILITY B.3): reading the JSONL back reconstructs
    /// the exact event stream that was ingested live.
    @Test func replayInvariant() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: SessionID(rawValue: "t"), backend: .claudeCode, worktree: "/",
                createdAt: Date(timeIntervalSince1970: 0)))

        let decoder = ClaudeStreamDecoder()
        var live: [AgentEvent] = []
        for line in try Fixtures.lines("02-tool-approval") {
            for decoded in decoder.decode(line: line) {
                let appended = try await writer.append(
                    makeEvent(seq: 0, kind: decoded.kind))
                live.append(appended)
            }
        }
        try await writer.close()

        let (_, replayed) = try TranscriptReader(url: url).read()
        #expect(replayed == live)
    }
}
