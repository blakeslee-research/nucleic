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

    @Test func reverseReaderPublishesBoundedTailPagesWithoutFullDecodeBarrier() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: header)
        for index in 1...23 {
            try await writer.append(makeEvent(
                seq: 0,
                kind: .assistantText(TextChunk(
                    messageID: "m\(index)", text: "event \(index)", isPartial: false))))
        }
        try await writer.close()

        let reader = TranscriptReader(url: url)
        var offset: Int?
        var reconstructed: [AgentEvent] = []
        var pageSizes: [Int] = []
        repeat {
            let page = try reader.readReverseBatch(
                beforeByteOffset: offset, maximumEvents: 5,
                maximumEncodedBytes: 1_000_000)
            pageSizes.append(page.events.count)
            reconstructed.insert(contentsOf: page.events, at: 0)
            offset = page.nextByteOffset
        } while offset != nil

        #expect(pageSizes == [5, 5, 5, 5, 3])
        #expect(reconstructed.map(\.seq) == Array(1...23).map(UInt64.init))
        #expect(reconstructed == (try reader.read().events))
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

    @Test func headerWithoutRevertEpochDecodesAsNil() throws {
        // A header written by a build that predates the field (or an old build that re-encoded
        // one, stripping it) must decode cleanly as "epoch unknown". Encoding with a nil epoch
        // omits the key entirely — byte-identical to a legacy header — so this round-trip is
        // exactly the legacy-bytes case.
        let legacy = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let bytes = try legacy.encodedForWire()
        #expect(!String(decoding: bytes, as: UTF8.self).contains("revertEpoch"))
        #expect(try SessionHeader.decodeFromWire(bytes).revertEpoch == nil)
    }

    @Test func destinationHeaderCarriesRevertEpochAcrossTransfer() {
        let source = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/src/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000),
            revertEpoch: 3)
        let dest = TranscriptHeaderRewriter.destinationHeader(
            from: source, worktree: "/dst/wt", nativeTranscriptPath: nil, backendSessionID: nil)
        // The new owner continues the revert counter — restarting at 0 would make every
        // existing mirror of this session read as diverged.
        #expect(dest.revertEpoch == 3)
    }

    // MARK: header versioning + rewrite (mesh P5)

    @Test func rewriteHeaderRepointsPathsAndPreservesEvents() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let original = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            backendSessionID: "native-src", worktree: "/src/wt", model: "claude-opus-4-8",
            nativeTranscriptPath: "/src/native.jsonl",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: original)
        for kind: AgentEvent.Kind in [
            .assistantText(TextChunk(messageID: "m1", text: "one", isPartial: false)),
            .assistantText(TextChunk(messageID: "m2", text: "two", isPartial: false)),
        ] { try await writer.append(makeEvent(seq: 0, kind: kind)) }
        try await writer.close()

        // Rewrite the header for the destination: new paths, memory-carry kept.
        let destHeader = TranscriptHeaderRewriter.destinationHeader(
            from: original, worktree: "/dest/wt",
            nativeTranscriptPath: "/dest/native.jsonl", backendSessionID: "native-src")
        try TranscriptHeaderRewriter.rewrite(at: url, to: destHeader)

        let (readHeader, readEvents) = try TranscriptReader(url: url).read()
        #expect(readHeader.worktree == "/dest/wt")
        #expect(readHeader.nativeTranscriptPath == "/dest/native.jsonl")
        #expect(readHeader.backendSessionID == "native-src")
        // Identity fields preserved.
        #expect(readHeader.sessionID == original.sessionID)
        #expect(readHeader.version == original.version)
        #expect(readHeader.createdAt == original.createdAt)
        // Every event line survives, in order.
        #expect(readEvents.count == 2)
        #expect(readEvents.compactMap {
            if case .assistantText(let c) = $0.kind { return c.text } else { return nil }
        } == ["one", "two"])
    }

    @Test func rewriteHeaderCanDropBackendSessionIDForFreshContext() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = SessionHeader(
            sessionID: SessionID(rawValue: "t"), backend: .claudeCode,
            backendSessionID: "native-src", worktree: "/src", model: nil,
            createdAt: Date(timeIntervalSince1970: 1))
        let writer = try TranscriptWriter(url: url, header: original)
        try await writer.append(makeEvent(seq: 0, kind: .assistantText(TextChunk(messageID: "m", text: "x", isPartial: false))))
        try await writer.close()

        // Fresh-context fallback: nativeTranscriptPath + backendSessionID cleared.
        let fresh = TranscriptHeaderRewriter.destinationHeader(
            from: original, worktree: "/dest", nativeTranscriptPath: nil, backendSessionID: nil)
        try TranscriptHeaderRewriter.rewrite(at: url, to: fresh)
        let (readHeader, readEvents) = try TranscriptReader(url: url).read()
        #expect(readHeader.backendSessionID == nil)
        #expect(readHeader.nativeTranscriptPath == nil)
        #expect(readEvents.count == 1)  // our JSONL stays the UI truth
    }

    @Test func headerVersionSupportBounds() {
        #expect(SessionHeader.currentVersion <= SessionHeader.maxSupported)
        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t"), backend: .claudeCode,
            worktree: "/x", createdAt: Date(timeIntervalSince1970: 1))
        #expect(header.version == SessionHeader.currentVersion)
        // A future header version exceeds what we support — the import's version-mismatch gate.
        #expect(SessionHeader.maxSupported + 1 > SessionHeader.maxSupported)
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

    // MARK: - Render-index port (codec promotion, HYDRANGEA_SDK_DESIGN §5.5)

    private func portHeader() -> SessionHeader {
        SessionHeader(
            sessionID: SessionID(rawValue: "t-session"), backend: .claudeCode,
            worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    }

    /// The app factory wires the live render index; the plain initializer — the portable path the
    /// promoted codec exposes, and the one every mirror writer uses — writes no derived sibling at
    /// all. The transcript bytes are identical either way: the index is derived, never part of the
    /// canonical stream.
    @Test func appOwnedWriterInstallsRenderIndex() async throws {
        let appURL = tempURL()
        let plainURL = tempURL()
        defer {
            try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: plainURL.deletingLastPathComponent())
        }
        let kind = AgentEvent.Kind.assistantText(
            TextChunk(messageID: "m", text: "x", isPartial: false))

        let appWriter = try TranscriptWriter.appOwned(url: appURL, header: portHeader())
        try await appWriter.append(makeEvent(seq: 0, kind: kind))
        try await appWriter.close()

        let plainWriter = try TranscriptWriter(url: plainURL, header: portHeader())
        try await plainWriter.append(makeEvent(seq: 0, kind: kind))
        try await plainWriter.close()

        #expect(FileManager.default.fileExists(
            atPath: TranscriptRenderIndex.url(for: appURL).path))
        #expect(!FileManager.default.fileExists(
            atPath: TranscriptRenderIndex.url(for: plainURL).path))
        let appBytes = try Data(contentsOf: appURL)
        let plainBytes = try Data(contentsOf: plainURL)
        #expect(appBytes == plainBytes)
    }

    /// The conditional invalidate on the new-transcript path: before promotion the initializer
    /// unconditionally dropped a stale derived index whenever the appender could not be built.
    /// With no port injected there is no index to drop, so a portable writer must leave an
    /// existing sibling exactly where it found it — on first open and on reopen-for-append alike.
    @Test func writerWithoutPortNeverTouchesTheIndexFile() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let indexURL = TranscriptRenderIndex.url(for: url)
        let sentinel = Data("STALE-INDEX-SENTINEL\n".utf8)
        try sentinel.write(to: indexURL)
        let kind = AgentEvent.Kind.assistantText(
            TextChunk(messageID: "m", text: "x", isPartial: false))

        let writer = try TranscriptWriter(url: url, header: portHeader())
        try await writer.append(makeEvent(seq: 0, kind: kind))
        try await writer.close()
        #expect(try Data(contentsOf: indexURL) == sentinel)

        let resumed = try TranscriptWriter(appendingTo: url, lastSeq: 1)
        try await resumed.append(makeEvent(seq: 0, kind: kind))
        try await resumed.close()
        #expect(try Data(contentsOf: indexURL) == sentinel)
    }

    /// Revert rewrites every canonical offset, so `truncate(to:header:)` rebuilds the derived index
    /// through the port and reattaches to it: the reader validates against the retained tail rather
    /// than the pre-revert sequence.
    @Test func truncateRebuildsIndexThroughThePort() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let header = portHeader()
        let writer = try TranscriptWriter.appOwned(url: url, header: header)
        var retained: [AgentEvent] = []
        for text in ["one", "two", "three"] {
            let appended = try await writer.append(
                makeEvent(seq: 0, kind: .assistantText(
                    TextChunk(messageID: text, text: text, isPartial: false))))
            if retained.count < 2 { retained.append(appended) }
        }
        try await writer.truncate(to: retained, header: header)
        try await writer.close()

        let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
        let validation = try reader.validate(expectedLastSequence: 2)
        #expect(validation.header.transcriptID == header.sessionID)
        let batch = try reader.readReverseBatch(maximumRecords: 10)
        #expect(batch.records.map(\.sequence) == [1, 2])
    }

    // MARK: - Tool-call coalescing

    private func toolEvent(_ seq: UInt64, _ id: String, _ name: String, _ path: String) -> AgentEvent {
        makeEvent(seq: seq, kind: .toolCallCompleted(
            ToolCall(toolCallID: id, name: name, input: ["file_path": .string(path)])))
    }

    @Test func hidesLegacyMeshCoordinationUserRows() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 1, kind: .userText(TextChunk(
                messageID: "legacy-mesh",
                text: "[Mesh message from \"File Lock Deadlock Alert\" on octopus]\ninternal",
                isPartial: false))),
            makeEvent(seq: 2, kind: .userText(TextChunk(
                messageID: "actual-user", text: "hello", isPartial: false))),
        ])

        #expect(items.count == 1)
        guard case .event(let event) = items[0], case .userText(let chunk) = event.kind else {
            Issue.record("expected the real user message to remain"); return
        }
        #expect(chunk.text == "hello")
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

    @Test func singleToolCallStaysUngrouped() {
        let items = TranscriptProjection.items([toolEvent(0, "t1", "Read", "A.swift")])
        #expect(items.count == 1)
        if case .toolGroup = items[0] { Issue.record("a lone tool call must not become a group") }
    }

    @Test func nonToolEventBreaksTheRun() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            makeEvent(seq: 1, kind: .assistantText(TextChunk(messageID: "m", text: "hi", isPartial: false))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        // Prose between the two reads splits them — neither run reaches length 2.
        #expect(!items.contains { if case .toolGroup = $0 { return true } else { return false } })
    }

    @Test func debugEventDoesNotBreakAToolGroup() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            // A hidden token-usage tally lands mid-run: it must not split the two reads
            // into separate cards (which would leave a gap where the invisible row was).
            makeEvent(seq: 1, kind: .usage(Usage(outputTokens: 42))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        // The two reads still coalesce; the debug row is held aside (and would render
        // after the group only when "advanced detail" is on).
        guard let group = items.first(where: { if case .toolGroup = $0 { return true } else { return false } }),
              case .toolGroup(_, _, let calls) = group else {
            Issue.record("a debug event between two tool calls must not break the group"); return
        }
        #expect(calls.count == 2)
    }

    @Test func emptyThinkingDoesNotBreakAToolGroup() {
        // Claude streams a finalized empty thinking block whenever the reasoning is
        // redacted; the view renders nothing for it, so it must not split a tool run.
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Grep", "A.swift"),
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "", isPartial: false))),
            makeEvent(seq: 2, kind: .raw(Raw(native: ["subtype": "thinking_tokens"]))),
            toolEvent(3, "t2", "Read", "B.swift"),
        ])
        guard let group = items.first(where: { if case .toolGroup = $0 { return true } else { return false } }),
              case .toolGroup(_, _, let calls) = group else {
            Issue.record("an empty thinking block between two tool calls must not break the group"); return
        }
        #expect(calls.count == 2)
    }

    @Test func emptyThinkingIsDroppedRatherThanTrailingTheGroup() {
        // A long tool run interleaved with redacted (empty) thinking: each empty block is a
        // distinct message, so each used to survive as its own item, held aside by the
        // coalescer and re-emitted *after* the group. Those rows draw nothing, but each still
        // claimed one 6pt gap in the transcript's spaced VStack — a long Bash run stacked them
        // into a large band of blank space below the card. They must not reach the view at all.
        var events: [AgentEvent] = []
        for i in 0..<10 {
            events.append(toolEvent(UInt64(i * 2), "t\(i)", "Bash", "swift build"))
            events.append(makeEvent(seq: UInt64(i * 2 + 1),
                                    kind: .thinking(TextChunk(messageID: "m\(i)", text: "", isPartial: false))))
        }
        let items = TranscriptProjection.items(events)
        #expect(!items.contains { $0.isEmptyThinking })
        // The ten calls still read as exactly one card, and nothing trails it.
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("ten adjacent Bash calls must coalesce into one group"); return
        }
        #expect(calls.count == 10)
    }

    @Test func streamingThinkingSurvivesItsEmptyFirstDelta() {
        // The canonical advanced-detail projection judges the row on accumulated text, not the
        // first empty delta. The ordinary conversation then filters the completed thought trace.
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .thinking(TextChunk(messageID: "m1", text: "", isPartial: true))),
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "pondering", isPartial: true))),
        ])
        #expect(items.count == 1)
        guard case .thinking(_, let text, _) = items[0] else {
            Issue.record("a thinking block that streamed real text must survive"); return
        }
        #expect(text == "pondering")
        #expect(items[0].isDebug)
        #expect(TranscriptProjection.hidingAdvancedDetail(in: items).isEmpty)
    }

    @Test func thoughtTraceDoesNotBreakAToolGroup() {
        // Thought traces are advanced-only, so they must not split the ordinary conversation's
        // consecutive tool calls. The canonical projection retains the trace after the group.
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "pondering", isPartial: false))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("a thought trace between tool calls must not break the group"); return
        }
        #expect(calls.count == 2)
        #expect(items.count == 2)
        #expect(items[1].isDebug)
        #expect(TranscriptProjection.hidingAdvancedDetail(in: items).count == 1)
    }

    // MARK: - Thinking-tokens meter (advanced detail)

    /// A `system/thinking_tokens` progress ping at `atOffset` seconds into the run, carrying
    /// the cumulative estimate and per-ping delta the projection coalesces into one meter.
    private func tokensEvent(_ seq: UInt64, total: Int, delta: Int, atOffset: TimeInterval) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "t-session"),
            seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000 + atOffset),
            backend: .claudeCode,
            nativeType: "system/thinking_tokens",
            kind: .raw(Raw(native: [
                "subtype": "thinking_tokens",
                "estimated_tokens": .number(Double(total)),
                "estimated_tokens_delta": .number(Double(delta)),
            ])))
    }

    @Test func thinkingTokensPingsCoalesceIntoOneLiveMeter() {
        let items = TranscriptProjection.items([
            tokensEvent(0, total: 50, delta: 50, atOffset: 0),
            tokensEvent(1, total: 320, delta: 270, atOffset: 1.2),
            tokensEvent(2, total: 1450, delta: 1130, atOffset: 4.0),
        ])
        #expect(items.count == 1)
        guard case .thinkingTokens(_, let total, let delta, let elapsed) = items[0] else {
            Issue.record("expected a single coalesced .thinkingTokens meter"); return
        }
        #expect(total == 1450)               // latest cumulative estimate wins
        #expect(delta == 1130)               // latest per-ping delta
        #expect(abs(elapsed - 4.0) < 0.0001)  // elapsed from the run's first ping to its last
    }

    @Test func thinkingTokensMeterIsDebugAndDoesNotBreakAToolGroup() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            tokensEvent(1, total: 80, delta: 80, atOffset: 0),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        // The meter is invisible to grouping (held aside), so the two reads still coalesce.
        guard let group = items.first(where: { if case .toolGroup = $0 { return true } else { return false } }),
              case .toolGroup(_, _, let calls) = group else {
            Issue.record("a thinking-tokens meter must not split a tool run"); return
        }
        #expect(calls.count == 2)
        // It re-emits after the group as a debug row (shown only with advanced detail on).
        #expect(items.contains { if case .thinkingTokens = $0 { return $0.isDebug } else { return false } })
    }

    @Test func thinkingDeltasKeepTheTokenMeterRunOpen() {
        let items = TranscriptProjection.items([
            tokensEvent(0, total: 50, delta: 50, atOffset: 0),
            // A thinking delta interleaves; it updates an existing row, so it must not split
            // the meter run into two.
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "pondering", isPartial: true))),
            tokensEvent(2, total: 200, delta: 150, atOffset: 2),
        ])
        let meters = items.filter { if case .thinkingTokens = $0 { return true } else { return false } }
        #expect(meters.count == 1)
        guard case .thinkingTokens(_, let total, _, _) = meters[0] else { return }
        #expect(total == 200)
    }

    @Test func thinkingTokensRunEndsAtABoundaryAndAResetStartsANewMeter() {
        let items = TranscriptProjection.items([
            tokensEvent(0, total: 500, delta: 500, atOffset: 0),
            tokensEvent(1, total: 900, delta: 400, atOffset: 1),
            toolEvent(2, "t1", "Read", "A.swift"),   // a real boundary ends the run
            tokensEvent(3, total: 120, delta: 120, atOffset: 5),  // new session: cumulative drops
        ])
        let totals = items.compactMap { item -> Int? in
            if case .thinkingTokens(_, let total, _, _) = item { return total }
            return nil
        }
        #expect(totals == [900, 120])
    }

    @Test func tokenCountIsCompactedPast999() {
        #expect(TokenFormatting.short(0) == "0")
        #expect(TokenFormatting.short(50) == "50")
        #expect(TokenFormatting.short(999) == "999")
        #expect(TokenFormatting.short(1000) == "1.0k")
        #expect(TokenFormatting.short(1400) == "1.4k")
        #expect(TokenFormatting.short(1450) == "1.4k")  // truncates, never rounds up
        #expect(TokenFormatting.short(1499) == "1.4k")
        #expect(TokenFormatting.short(1500) == "1.5k")
        #expect(TokenFormatting.short(12345) == "12.3k")
    }

    @Test func elapsedTimeFormatting() {
        #expect(TokenFormatting.elapsed(0) == "0.0s")
        #expect(TokenFormatting.elapsed(12.34) == "12.3s")
        #expect(TokenFormatting.elapsed(59.9) == "59.9s")
        #expect(TokenFormatting.elapsed(60) == "1m 00s")
        #expect(TokenFormatting.elapsed(65) == "1m 05s")
        #expect(TokenFormatting.elapsed(125) == "2m 05s")
    }

    @Test func toolGroupSignatureIsStableAndContentAddressed() {
        let a = ToolCall(toolCallID: "x", name: "Read", input: ["file_path": "A.swift"])
        let a2 = ToolCall(toolCallID: "y", name: "Read", input: ["file_path": "A.swift"])  // same content, diff id
        let b = ToolCall(toolCallID: "z", name: "Read", input: ["file_path": "B.swift"])
        #expect(TranscriptProjection.toolGroupSignature([a]) == TranscriptProjection.toolGroupSignature([a2]))
        #expect(TranscriptProjection.toolGroupSignature([a]) != TranscriptProjection.toolGroupSignature([b]))
    }

    @Test func editFileChangeFoldsIntoItsToolCall() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t1", name: "Edit", input: ["file_path": "A.swift"]))),
            makeEvent(seq: 1, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: "t1"))),
        ])
        // The edit row already shows the path; the separate "Update <path>" line is folded away.
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0] else {
            Issue.record("expected the edit tool row to remain"); return
        }
        #expect(call.name == "Edit")
    }

    /// Codex reports its native writes as bare `fileChange` events — no Edit/Write tool lifecycle
    /// to fold into. Such a change projects to the same kind of `Edit` **tool card** a Claude edit
    /// does, which is what puts both backends on one set of grouping/lock/summary rules.
    @Test func unmatchedFileChangeBecomesAnEditCard() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: nil))),
        ])
        #expect(items.count == 1)
        guard case .tool(_, let call, _, let finished, _) = items[0] else {
            Issue.record("a file change with no matching call should render as an edit card"); return
        }
        #expect(call.name == "Edit")
        #expect(call.input["file_path"]?.stringValue == "A.swift")
        #expect(finished)
    }

    /// A Codex patch touching several files reports one `fileChange` per path, all sharing one item
    /// id. Each must get its own card (identified per event, not per item id) and the run must
    /// coalesce into a single block — the same card a run of Claude edits produces.
    @Test func codexFileChangesCoalesceIntoOneGroup() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: "item_7"))),
            makeEvent(seq: 1, kind: .fileChange(
                FileChange(path: "B.swift", kind: .add, toolCallID: "item_7"))),
            makeEvent(seq: 2, kind: .fileChange(
                FileChange(path: "C.swift", kind: .delete, toolCallID: "item_7"))),
        ])
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the three writes to coalesce into one block"); return
        }
        #expect(calls.count == 3)
        #expect(calls.map { $0.call.input["file_path"]?.stringValue } == ["A.swift", "B.swift", "C.swift"])
        // Distinct row identities, despite the one shared Codex item id.
        #expect(Set(calls.map(\.call.toolCallID)).count == 3)
    }

    /// A Codex write coalesces with the ordinary tool calls around it exactly as a Claude edit
    /// does, instead of splitting the run into three separate cards.
    @Test func codexFileChangeCoalescesWithNeighbouringToolCalls() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t1", name: "Read", input: ["file_path": "A.swift"]))),
            makeEvent(seq: 1, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: "item_7"))),
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t2", name: "Bash", input: ["command": "swift build"]))),
        ])
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the write to join the surrounding run"); return
        }
        #expect(calls.map(\.call.name) == ["Read", "Edit", "Bash"])
    }

    // MARK: - Subagent (orchestration) nesting

    /// The supervisor channel is a conversation, not generic tool output. Its calls must stay
    /// separate even when the model issues a reply and then immediately resumes supervision.
    @Test func orchestraConversationCallsStayOutOfGenericToolGroups() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(
                    toolCallID: "reply", name: MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName,
                    input: ["worker_id": "worker", "reply": "Proceed."]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(
                    toolCallID: "supervise", name: MCPApprovalServer.qualifiedOrchestraSuperviseToolName,
                    input: [:]))),
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "read", name: "Read", input: ["file_path": "README.md"]))),
        ])

        #expect(items.count == 3)
        for (item, expectedID) in zip(items, ["reply", "supervise", "read"]) {
            guard case .tool(let id, _, _, _, _) = item else {
                Issue.record("expected a standalone orchestra/consecutive tool card")
                return
            }
            #expect(id == expectedID)
        }
    }

    /// A spawned subagent's inner tool calls arrive in this same stream tagged with a
    /// `parentToolCallID`. They must be scoped out of the top level — so the parent `Task`
    /// spawns stay adjacent and the orchestration card forms from them alone, rather than
    /// interleaving and breaking the all-subagent run — and nested under their spawn as the
    /// agent's own activity stream.
    @Test func subagentInnerCallsNestUnderTheirSpawn() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task2", name: "Task", input: ["description": "B"]))),
            // Subagent A's internal work — would otherwise land as top-level rows between
            // the spawns and the next turn, breaking the all-subagent run.
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Read", input: ["file_path": "X.swift"],
                         parentToolCallID: "task1"))),
            makeEvent(seq: 3, kind: .toolResult(
                ToolResult(toolCallID: "in1", content: "...", isError: false))),
            makeEvent(seq: 4, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in2", name: "Bash", input: ["command": "ls"],
                         parentToolCallID: "task2"))),
            makeEvent(seq: 5, kind: .toolResult(
                ToolResult(toolCallID: "in2", content: "x", isError: false))),
        ])
        // Only the two Task spawns survive at the top level, coalesced — exactly the
        // all-subagent group the orchestration card needs.
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the two Task spawns to coalesce into one group"); return
        }
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.call.name == "Task" })
        // Each spawn carries its own inner call as a nested child.
        guard case .tool(_, let inner1, _, _, _)? = calls.first?.children.first else {
            Issue.record("subagent A's Read should nest under its spawn"); return
        }
        #expect(inner1.name == "Read")
        guard case .tool(_, let inner2, let inner2Result, _, _)? = calls.last?.children.first else {
            Issue.record("subagent B's Bash should nest under its spawn"); return
        }
        #expect(inner2.name == "Bash")
        #expect(inner2Result != nil)  // the inner call's result folds into its nested row
    }

    /// A wave of subagent spawns followed by the main agent's *own* tool calls must not
    /// coalesce into one mixed group: the run splits at the subagent/ordinary boundary so the
    /// spawns form the all-subagent fan-out group (the orchestration card) and the Bash calls
    /// form their own tool group. A single merged group would fail the view's
    /// `allSatisfy(isSubagentCall)` gate and render as a generic block titled by the first
    /// spawn — silently swallowing the fan-out.
    @Test func subagentSpawnsDoNotCoalesceWithFollowingToolCalls() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Agent", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task2", name: "Agent", input: ["description": "B"]))),
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task3", name: "Agent", input: ["description": "C"]))),
            // The main agent's own follow-up work — these must break the run, not join it.
            makeEvent(seq: 3, kind: .toolCallCompleted(
                ToolCall(toolCallID: "b1", name: "Bash", input: ["command": "ls docs"]))),
            makeEvent(seq: 4, kind: .toolCallCompleted(
                ToolCall(toolCallID: "b2", name: "Bash", input: ["command": "head PLAN.md"]))),
        ])
        #expect(items.count == 2)
        guard case .toolGroup(_, _, let spawns) = items[0] else {
            Issue.record("expected the three Agent spawns to form their own fan-out group"); return
        }
        #expect(spawns.count == 3)
        #expect(spawns.allSatisfy { TranscriptProjection.isSubagentSpawn($0.call) })
        guard case .toolGroup(_, _, let bashes) = items[1] else {
            Issue.record("expected the two Bash calls to form their own tool group"); return
        }
        #expect(bashes.count == 2)
        #expect(bashes.allSatisfy { $0.call.name == "Bash" })
    }

    /// The inverse ordering — the agent's own tool calls first, then a subagent spawn — splits
    /// at the same boundary: the leading Bash calls group, and the lone spawn drops out as its
    /// own subagent row rather than tailing the tool group.
    @Test func toolCallsDoNotCoalesceWithFollowingSubagentSpawn() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "b1", name: "Bash", input: ["command": "ls"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "b2", name: "Bash", input: ["command": "pwd"]))),
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
        ])
        #expect(items.count == 2)
        guard case .toolGroup(_, _, let bashes) = items[0] else {
            Issue.record("expected the two Bash calls to coalesce"); return
        }
        #expect(bashes.count == 2)
        guard case .tool(_, let spawn, _, _, _) = items[1] else {
            Issue.record("expected the lone spawn to render as its own subagent row"); return
        }
        #expect(spawn.name == "Task")
    }

    @Test func loneSubagentNestsInnerCallsAndKeepsItsReport() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Bash", input: ["command": "ls"],
                         parentToolCallID: "task1"))),
            makeEvent(seq: 2, kind: .toolResult(
                ToolResult(toolCallID: "in1", content: "x", isError: false))),
            // The subagent's own result (parent is nil — it's the main agent's Task) stays.
            makeEvent(seq: 3, kind: .toolResult(
                ToolResult(toolCallID: "task1", content: "done", isError: false))),
        ])
        #expect(items.count == 1)
        guard case .tool(_, let call, let result, _, let children) = items[0] else {
            Issue.record("expected a lone subagent tool row"); return
        }
        #expect(call.name == "Task")
        #expect(result != nil)  // the Task's own report is preserved
        #expect(children.count == 1)  // its inner Bash nests beneath it
    }

    @Test func subagentInnerFileChangeDoesNotLeak() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Edit", input: ["file_path": "X.swift"],
                         parentToolCallID: "task1"))),
            // The decoder infers a file change for the subagent's edit; it folds into the
            // nested edit row, never a top-level standalone "Update <path>" row.
            makeEvent(seq: 2, kind: .fileChange(
                FileChange(path: "X.swift", kind: .update, toolCallID: "in1"))),
        ])
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, let children) = items[0], call.name == "Task" else {
            Issue.record("expected only the Task spawn at the top level"); return
        }
        // The inner edit nests; the inferred file change folded into it (not a separate row).
        #expect(children.count == 1)
        guard case .tool(_, let inner, _, _, _) = children[0] else {
            Issue.record("expected the inner edit to nest"); return
        }
        #expect(inner.name == "Edit")
    }

    /// A subagent's prose and thinking carry the same parent link, so they nest under the
    /// spawn rather than leaking into the main conversation as top-level rows.
    @Test func subagentProseAndThinkingNestUnderTheirSpawn() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .thinking(
                TextChunk(messageID: "sm1", text: "weighing options", isPartial: false,
                          parentToolCallID: "task1"))),
            makeEvent(seq: 2, kind: .assistantText(
                TextChunk(messageID: "sm2", text: "Found it.", isPartial: false,
                          parentToolCallID: "task1"))),
        ])
        // Nothing leaks: the only top-level item is the spawn.
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, let children) = items[0], call.name == "Task" else {
            Issue.record("expected only the Task spawn at the top level"); return
        }
        // Its thinking and prose nest beneath it, in order.
        #expect(children.count == 2)
        guard case .thinking(_, let thought, _) = children[0] else {
            Issue.record("expected the subagent's thinking to nest first"); return
        }
        #expect(thought == "weighing options")
        guard case .assistant(_, let prose, _) = children[1] else {
            Issue.record("expected the subagent's prose to nest second"); return
        }
        #expect(prose == "Found it.")

        // Default conversation rendering strips nested traces too; advanced detail keeps the
        // canonical children above intact.
        let visible = TranscriptProjection.hidingAdvancedDetail(in: items)
        guard case .tool(_, _, _, _, let visibleChildren) = visible[0] else {
            Issue.record("expected the Task spawn after filtering"); return
        }
        #expect(visibleChildren.count == 1)
        guard case .assistant(_, let visibleProse, _) = visibleChildren[0] else {
            Issue.record("expected only the subagent prose without advanced detail"); return
        }
        #expect(visibleProse == "Found it.")
    }

    @Test func editFileChangesDoNotBreakAToolGroup() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t1", name: "Edit", input: ["file_path": "A.swift"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t2", name: "Edit", input: ["file_path": "B.swift"]))),
            makeEvent(seq: 2, kind: .fileChange(FileChange(path: "A.swift", kind: .update, toolCallID: "t1"))),
            makeEvent(seq: 3, kind: .fileChange(FileChange(path: "B.swift", kind: .update, toolCallID: "t2"))),
        ])
        // Folding the changes away leaves the two edits adjacent, so they still coalesce.
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the two edits to coalesce"); return
        }
        #expect(calls.count == 2)
    }

    // MARK: - Lock-lifecycle folding (LOCKING §4)

    private func lockNote(_ seq: UInt64, _ state: NoteLock.State, _ paths: [String]) -> AgentEvent {
        makeEvent(seq: seq, kind: .note(
            NoteEvent(text: "lock", lockEvent: true, lock: NoteLock(state: state, paths: paths))))
    }

    /// A lock note for a file lands *after* its edit's tool-use start (the lock is acquired at the
    /// permission gate, after the card is anchored), so as a standalone row it always sorts after
    /// the call. The display projection folds it onto that call instead, keyed by tool-call id, so
    /// the lock reads as bracketing the edit. The whole acquired→released trail rides the card.
    @Test func lockNoteFoldsOntoItsEditCard() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(0, "t1", "Edit", "A.swift"),
            lockNote(1, .acquired, ["A.swift"]),
            lockNote(2, .released, ["A.swift"]),
        ], worktreeRoot: nil)
        // The notes fold away; only the edit card remains as a row.
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0], call.name == "Edit" else {
            Issue.record("expected the edit card to be the only row"); return
        }
        #expect(lockLines["t1"]?.map(\.state) == [.acquired, .released])
    }

    /// A lock whose file was never edited in view (a launch-reconstructed lock, a release for
    /// another session's path) has no card to fold onto, so it stays a standalone row — never lost.
    @Test func unmatchedLockNoteStaysStandalone() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(0, "t1", "Edit", "A.swift"),
            lockNote(1, .released, ["Z.swift"]),
        ], worktreeRoot: nil)
        #expect(lockLines.isEmpty)
        #expect(items.count == 2)
        guard case .event(let event) = items[1], case .note(let note) = event.kind,
              note.lock?.state == .released else {
            Issue.record("expected the unmatched lock note to remain a standalone row"); return
        }
    }

    /// Orchestra workers edit in separate session transcripts while their supervisor owns the
    /// lock. With no worker edit card to path-match in the parent chat, the lifecycle belongs to
    /// the supervisor's drain card rather than becoming an anonymous standalone line.
    @Test func orchestraWorkerLockFoldsOntoSupervisingCard() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(
                0, "supervise-1", MCPApprovalServer.qualifiedOrchestraSuperviseToolName, ""),
            lockNote(1, .waiting, ["Worker.swift"]),
            lockNote(2, .acquired, ["Worker.swift"]),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0] else {
            Issue.record("expected only the supervising card to remain"); return
        }
        #expect(call.toolCallID == "supervise-1")
        #expect(lockLines["supervise-1"]?.map(\.state) == [.waiting, .acquired])
    }

    /// A tool call's `file_path` is often absolute; the note's paths are repo-relative. Stripping
    /// the worktree root makes them comparable, so the fold still finds the card.
    @Test func lockNoteMatchesAbsoluteEditPathViaWorktreeRoot() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(0, "t1", "Edit", "/tmp/wt/Sources/A.swift"),
            lockNote(1, .acquired, ["Sources/A.swift"]),
        ], worktreeRoot: "/tmp/wt")
        #expect(items.count == 1)
        #expect(lockLines["t1"]?.map(\.state) == [.acquired])
    }

    /// One turn-end release covering several files folds per file onto each file's own card, so
    /// every edit brackets cleanly instead of the whole release piling onto one card.
    @Test func multiFileLockNoteSplitsAcrossEachCard() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(0, "t1", "Edit", "A.swift"),
            toolEvent(1, "t2", "Edit", "B.swift"),
            lockNote(2, .released, ["A.swift", "B.swift"]),
        ], worktreeRoot: nil)
        #expect(lockLines["t1"]?.first?.state == .released)
        #expect(lockLines["t1"]?.first?.paths == ["A.swift"])
        #expect(lockLines["t2"]?.first?.paths == ["B.swift"])
        // The two edits still coalesce (the release folded away, not splitting the run).
        #expect(items.count == 1)
        if case .toolGroup = items[0] {} else { Issue.record("expected the two edits to coalesce") }
    }

    private func codexChange(_ seq: UInt64, _ path: String, id: String = "item_7") -> AgentEvent {
        makeEvent(seq: seq, kind: .fileChange(
            FileChange(path: path, kind: .update, toolCallID: id)))
    }

    /// A Codex write's card is synthesized from the `fileChange` the patch emits *after* it applies,
    /// while the PreToolUse gate takes its lock *before* — so `waiting`/`acquired` precede the card
    /// and a backward-only scan would leave them as free-floating rows above it. They fold forward
    /// onto the card instead, and the later `released` still folds backward onto the same card, so
    /// the whole trail rides the block exactly as it does for a Claude edit.
    @Test func lockNotesPrecedingACodexWriteFoldOntoItsCard() {
        let (items, lockLines) = TranscriptProjection.items([
            lockNote(0, .waiting, ["A.swift"]),
            lockNote(1, .acquired, ["A.swift"]),
            codexChange(2, "A.swift"),
            lockNote(3, .released, ["A.swift"]),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0], call.name == "Edit" else {
            Issue.record("expected only the synthesized edit card to remain"); return
        }
        #expect(lockLines[call.toolCallID]?.map(\.state) == [.waiting, .acquired, .released])
    }

    /// One patch, several files: the pre-write lock note names every path it took, and each path
    /// folds onto its own card inside the block — the multi-file split the backward scan already
    /// does for a turn-end release, in the forward direction.
    @Test func multiFileLockNoteSplitsAcrossCodexWriteCards() {
        let (items, lockLines) = TranscriptProjection.items([
            lockNote(0, .acquired, ["A.swift", "B.swift"]),
            codexChange(1, "A.swift"),
            codexChange(2, "B.swift"),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0], calls.count == 2 else {
            Issue.record("expected the two writes to coalesce"); return
        }
        #expect(lockLines[calls[0].call.toolCallID]?.first?.paths == ["A.swift"])
        #expect(lockLines[calls[1].call.toolCallID]?.first?.paths == ["B.swift"])
    }

    /// Forward folding is bounded to the adjacent run of writes: a lock note separated from the
    /// write by an ordinary row has no card to bracket and stays standalone, exactly as before.
    @Test func lockNoteSeparatedFromACodexWriteStaysStandalone() {
        let (items, lockLines) = TranscriptProjection.items([
            lockNote(0, .acquired, ["A.swift"]),
            makeEvent(seq: 1, kind: .assistantText(
                TextChunk(messageID: "m0", text: "editing now", isPartial: false))),
            codexChange(2, "A.swift"),
        ], worktreeRoot: nil)
        #expect(lockLines.isEmpty)
        #expect(items.count == 3)
        guard case .event(let event) = items[0], case .note = event.kind else {
            Issue.record("expected the separated lock note to remain a standalone row"); return
        }
    }

    /// Forward folding is scoped to cards that anchor after their lock. A Claude edit's card is
    /// already in view when its lock note lands, so a note that *precedes* one (a lock
    /// reconstructed at launch) keeps its existing standalone rendering.
    @Test func lockNotePrecedingAClaudeEditCardStaysStandalone() {
        let (items, lockLines) = TranscriptProjection.items([
            lockNote(0, .acquired, ["A.swift"]),
            toolEvent(1, "t1", "Edit", "A.swift"),
        ], worktreeRoot: nil)
        #expect(lockLines.isEmpty)
        #expect(items.count == 2)
        guard case .event(let event) = items[0], case .note = event.kind else {
            Issue.record("expected the lock note to stay standalone above the edit"); return
        }
    }

    /// A partial match (some paths land on a card, some don't) stays a single standalone row rather
    /// than splitting — so no path is silently dropped and nothing double-renders.
    @Test func partiallyMatchedLockNoteStaysStandalone() {
        let (items, lockLines) = TranscriptProjection.items([
            toolEvent(0, "t1", "Edit", "A.swift"),
            lockNote(1, .released, ["A.swift", "Z.swift"]),
        ], worktreeRoot: nil)
        #expect(lockLines.isEmpty)
        #expect(items.count == 2)
        guard case .event = items[1] else {
            Issue.record("a partially-matched lock note should stay standalone"); return
        }
    }

    // MARK: - Narrated tool-card suppression (VM control)

    private func vmControlEvent(
        _ seq: UInt64, _ id: String, _ op: String,
        name: String = MCPApprovalServer.qualifiedMacVMControlToolName
    ) -> AgentEvent {
        makeEvent(seq: seq, kind: .toolCallCompleted(
            ToolCall(toolCallID: id, name: name, input: ["op": .string(op)])))
    }

    private func narrationNote(_ seq: UInt64, _ text: String) -> AgentEvent {
        makeEvent(seq: seq, kind: .note(NoteEvent(text: text, icon: "power", narratesTool: true)))
    }

    /// A `mac_vm_control` op the backend narrates ("Shutting down the macOS VM…") drops its generic
    /// tool card in favor of that pretty inline line — the card would just repeat the call.
    @Test func narratedVMControlCardDropsInFavorOfItsNote() {
        let (items, _) = TranscriptProjection.items([
            vmControlEvent(0, "v1", "stop"),
            narrationNote(1, "Shutting down the macOS VM…"),
        ], worktreeRoot: nil)
        // Only the pretty line survives; the redundant card is gone.
        #expect(items.count == 1)
        guard case .event(let event) = items[0], case .note(let note) = event.kind,
              note.narratesTool, note.text == "Shutting down the macOS VM…" else {
            Issue.record("expected only the narration note to remain"); return
        }
    }

    /// The suppression is note-driven: a control op with no narration note (a `status` query, or a
    /// no-op the backend chose not to narrate) keeps its card, so nothing silently vanishes.
    @Test func unnarratedVMControlCardIsKept() {
        let (items, _) = TranscriptProjection.items([
            vmControlEvent(0, "v1", "status"),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0],
              call.name == MCPApprovalServer.qualifiedMacVMControlToolName else {
            Issue.record("expected the un-narrated control card to remain"); return
        }
    }

    /// The drop only ever claims a VM-control card: a narration note whose nearest preceding card is
    /// some other tool leaves that card alone and stays a standalone row itself — never eating an
    /// unrelated card, and never lost.
    @Test func narrationNoteNeverDropsAnUnrelatedCard() {
        let (items, _) = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            narrationNote(1, "Shutting down the macOS VM…"),
        ], worktreeRoot: nil)
        #expect(items.count == 2)
        guard case .tool(_, let call, _, _, _) = items[0], call.name == "Read" else {
            Issue.record("expected the unrelated Read card to survive"); return
        }
        guard case .event = items[1] else {
            Issue.record("expected the orphan narration note to stay standalone"); return
        }
    }

    private func containerEvent(_ seq: UInt64, _ id: String, _ op: String) -> AgentEvent {
        makeEvent(seq: seq, kind: .toolCallCompleted(
            ToolCall(
                toolCallID: id,
                name: MCPApprovalServer.qualifiedLinuxContainerToolName,
                input: ["op": .string(op)])))
    }

    /// A `linux_container` lifecycle op the backend narrates ("Creating the Linux container…") drops
    /// its generic tool card in favor of that pretty inline line, just like a `*_vm_control` op.
    @Test func narratedContainerLifecycleCardDropsInFavorOfItsNote() {
        let (items, _) = TranscriptProjection.items([
            containerEvent(0, "c1", "create"),
            narrationNote(1, "Creating the Linux container…"),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .event(let event) = items[0], case .note(let note) = event.kind,
              note.narratesTool, note.text == "Creating the Linux container…" else {
            Issue.record("expected only the container narration note to remain"); return
        }
    }

    /// A `linux_container exec` carries no narration note (it shows the command + output), so its card
    /// survives even though `linux_container` is a narrated tool — the suppression is note-driven.
    @Test func unnarratedContainerExecCardIsKept() {
        let (items, _) = TranscriptProjection.items([
            containerEvent(0, "c1", "exec"),
        ], worktreeRoot: nil)
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _, _) = items[0],
              call.name == MCPApprovalServer.qualifiedLinuxContainerToolName else {
            Issue.record("expected the un-narrated container exec card to remain"); return
        }
    }

    /// An `exec` cold-start emits a *plain* progress note ("Starting the Linux container…", not
    /// `narratesTool`), so — unlike the lifecycle ops — the exec card is kept and the note sits
    /// alongside it, the way a VM exec's "Booting the … VM…" line does.
    @Test func containerExecColdStartNoteKeepsItsExecCard() {
        let coldStart = makeEvent(seq: 1, kind: .note(
            NoteEvent(text: "Starting the Linux container box…", icon: "hourglass")))
        let (items, _) = TranscriptProjection.items([
            containerEvent(0, "c1", "exec"),
            coldStart,
        ], worktreeRoot: nil)
        #expect(items.count == 2)
        guard case .tool(_, let call, _, _, _) = items[0],
              call.name == MCPApprovalServer.qualifiedLinuxContainerToolName else {
            Issue.record("expected the exec card to survive the plain cold-start note"); return
        }
        guard case .event(let event) = items[1], case .note(let note) = event.kind,
              !note.narratesTool, note.text == "Starting the Linux container box…" else {
            Issue.record("expected the plain cold-start note to stay standalone"); return
        }
    }
}
