import Foundation
import HydrangeaPluginClaude
import Testing
import HydrangeaCore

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
            model: "claude-fable-5-2",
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

    @Test func streamedReaderHandlesEventAcrossSeveralFileChunks() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: header)
        let large = String(repeating: "abcdefghij", count: 90_000) // ~900 KB JSONL event
        try await writer.append(makeEvent(
            seq: 0,
            kind: .assistantText(TextChunk(messageID: "large", text: large, isPartial: false))))
        try await writer.append(makeEvent(
            seq: 0,
            kind: .assistantText(TextChunk(messageID: "tail", text: "done", isPartial: false))))
        try await writer.close()

        let reader = TranscriptReader(url: url)
        #expect(try reader.readHeader() == header)
        let replay = try reader.read()
        #expect(replay.events.count == 2)
        #expect(replay.events.compactMap {
            if case .assistantText(let chunk) = $0.kind { return chunk.text }
            return nil
        } == [large, "done"])
    }

    // MARK: revert epoch (truncate + header stamp)

    @Test func truncateWithReplacementHeaderStampsLine0() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: header)
        var appended: [AgentEvent] = []
        for i in 1...5 {
            appended.append(try await writer.append(makeEvent(
                seq: 0,
                kind: .assistantText(TextChunk(messageID: "m\(i)", text: "t\(i)", isPartial: false)))))
        }

        // The revert path: keep 1..3 and stamp the bumped epoch into line 0 in the same rewrite.
        var stamped = header
        stamped.revertEpoch = 1
        try await writer.truncate(to: Array(appended.prefix(3)), header: stamped)

        let (readBack, events) = try TranscriptReader(url: url).read()
        #expect(readBack.revertEpoch == 1)
        #expect(events.map(\.seq) == [1, 2, 3])

        // `readHeader` decodes just line 0 to the same value.
        #expect(try TranscriptReader(url: url).readHeader().revertEpoch == 1)

        // The seq counter reset to the new tip — the next turn reuses seq 4 (why the epoch exists).
        let next = try await writer.append(makeEvent(
            seq: 0, kind: .assistantText(TextChunk(messageID: "m6", text: "new", isPartial: false))))
        #expect(next.seq == 4)
        try await writer.close()
    }

    // MARK: header versioning + rewrite (mesh P5)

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

    // MARK: - Render-index port (codec promotion, HYDRANGEA_SDK_DESIGN §5.5)

    // MARK: - Tool-call coalescing

    private func toolEvent(_ seq: UInt64, _ id: String, _ name: String, _ path: String) -> AgentEvent {
        makeEvent(seq: seq, kind: .toolCallCompleted(
            ToolCall(toolCallID: id, name: name, input: ["file_path": .string(path)])))
    }

    @Test func coalescesConsecutiveToolCallsIntoOneGroup() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            toolEvent(1, "t2", "Read", "B.swift"),
            toolEvent(2, "t3", "Edit", "C.swift"),
        ])
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected a .toolGroup"); return
        }
        #expect(calls.count == 3)
    }

    // MARK: - Thinking-tokens meter (advanced detail)

    // MARK: - Subagent (orchestration) nesting

    // MARK: - Lock-lifecycle folding (LOCKING §4)

    // MARK: - Narrated tool-card suppression (VM control)

}
