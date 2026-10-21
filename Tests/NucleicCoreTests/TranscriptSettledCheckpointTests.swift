import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

/// Settled snapshots for a turn that never finishes (an Orchestra supervisor can run for hours
/// across tens of thousands of events). Before mid-turn checkpoints, the settled stream only grew
/// at `runFinished`, so such a chat re-projected from event 0 on every update
/// (`settled_events=0` in the `slow_projection` log).
@Suite struct TranscriptSettledCheckpointTests {
  private static let base = Date(timeIntervalSince1970: 1_750_000_000)

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-settled-checkpoint-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: SessionID(rawValue: "checkpoint-session"), backend: .claudeCode,
      worktree: "/tmp/wt", createdAt: Self.base)
    return (url, header)
  }

  private func event(_ kind: AgentEvent.Kind, secondsIn: TimeInterval) -> AgentEvent {
    AgentEvent(
      sessionID: SessionID(rawValue: "checkpoint-session"), seq: 0,
      at: Self.base.addingTimeInterval(secondsIn), backend: .claudeCode,
      nativeType: "test", kind: kind)
  }

  /// One user message, then `steps` × (partial prose, final prose, a finished tool call, its
  /// result) and no `runFinished` — an open turn whose every entity closes promptly, so the
  /// projector can seal almost all of it. Events are spaced `secondsPerEvent` apart.
  private func openTurn(
    steps: Int, secondsPerEvent: TimeInterval, idPrefix: String = "",
    startingAt start: TimeInterval = 0, withUserMessage: Bool = true
  ) -> [AgentEvent] {
    var clock: TimeInterval = start
    func next(_ kind: AgentEvent.Kind) -> AgentEvent {
      defer { clock += secondsPerEvent }
      return event(kind, secondsIn: clock)
    }
    var events: [AgentEvent] = []
    if withUserMessage {
      events.append(next(.userText(TextChunk(
        messageID: "\(idPrefix)user-1", text: "Run it all", isPartial: false))))
    }
    for step in 0..<steps {
      events.append(next(.assistantText(TextChunk(
        messageID: "\(idPrefix)m\(step)", text: "working on \(step)", isPartial: true))))
      events.append(next(.assistantText(TextChunk(
        messageID: "\(idPrefix)m\(step)", text: "Working on step \(step).", isPartial: false))))
      events.append(next(.toolCallCompleted(ToolCall(
        toolCallID: "\(idPrefix)t\(step)", name: "Bash",
        input: ["command": .string("echo \(step)")]))))
      events.append(next(.toolResult(ToolResult(
        toolCallID: "\(idPrefix)t\(step)", content: .string("\(step)\n"), isError: false))))
    }
    return events
  }

  @discardableResult
  private func write(
    _ events: [AgentEvent], to url: URL, header: SessionHeader
  ) async throws -> [AgentEvent] {
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    var written: [AgentEvent] = []
    written.reserveCapacity(events.count)
    for event in events { written.append(try await writer.append(event)) }
    try await writer.close()
    return written
  }

  private func midTurnChunkCount(at url: URL) throws -> Int {
    let text = String(
      decoding: try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url)),
      as: UTF8.self)
    return text.components(separatedBy: "\"midTurn\":true").count - 1
  }

  /// `incremental(settled + tail) == fold(whole)` for the first `tailPrefix` events past the
  /// watermark — the property every checkpoint must keep.
  private func expectSeededProjectionMatches(
    settled: TranscriptRenderIndex.SettledHistory, canonical: [AgentEvent], tailPrefix: Int
  ) {
    let tail = canonical.filter { $0.seq > settled.watermarkSequence }
    let used = Array(tail.prefix(tailPrefix))
    let covered = canonical.filter { $0.seq <= settled.watermarkSequence + UInt64(used.count) }
    let reference = TranscriptProjection.items(covered, worktreeRoot: "/tmp/wt")
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let seeded = projector.update(events: used, worktreeRoot: "/tmp/wt")
    #expect(seeded.items == reference.items)
    #expect(seeded.lockLines == reference.lockLines)
  }

  // MARK: - Resume from a snapshot

  @Test func projectionResumesFromAMidTurnSnapshotFoldingOnlyTheTail() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: 400, secondsPerEvent: 1), to: url, header: header)
    // The standard policy needs 400 pending events AND five minutes: 1_601 events a second
    // apart trip both, so the live writer has already been checkpointing.
    #expect(try midTurnChunkCount(at: url) > 0)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: canonical.last?.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(settled.watermarkSequence > 0)
    #expect(settled.watermarkSequence < canonical.last!.seq)
    // The compact prefix replaced hundreds of deltas and the live tail is a small fraction.
    let tail = canonical.filter { $0.seq > settled.watermarkSequence }
    #expect(tail.count < canonical.count / 2)

    // Fold called with the tail only, and the result is exactly the whole-stream fold.
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let seeded = projector.update(events: tail, worktreeRoot: "/tmp/wt")
    let reference = TranscriptProjection.items(canonical, worktreeRoot: "/tmp/wt")
    #expect(seeded.items == reference.items)
    #expect(seeded.lockLines == reference.lockLines)
    #expect(projector.sealedEventCountForTesting <= tail.count)
  }

  @Test func midTurnSeedIsEquivalentAtEveryTailPrefix() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: 150, secondsPerEvent: 1), to: url, header: header)
    // A checkpoint at every opportunity, regardless of age.
    try TranscriptRenderIndex.rebuildSettledHistory(
      transcriptURL: url, events: canonical,
      policy: .init(minimumEvents: 20, maximumAge: 0, maximumEvents: 20, retryEvents: 10))
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: canonical.last?.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(try midTurnChunkCount(at: url) > 1)
    let tailCount = canonical.filter { $0.seq > settled.watermarkSequence }.count
    for prefix in Set([0, 1, 2, 3, 4, 5, 9, tailCount / 2, tailCount]).sorted() where prefix <= tailCount {
      expectSeededProjectionMatches(settled: settled, canonical: canonical, tailPrefix: prefix)
    }
  }

  // MARK: - Backfill

  @Test func backfillCreatesTheSnapshotOnceForAnUncheckpointedLongTurn() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // Spaced a hundredth of a second apart, the turn is far younger than five minutes, so the
    // live writer takes no checkpoint: this is the pre-feature transcript.
    let canonical = try await write(
      openTurn(steps: 200, secondsPerEvent: 0.01), to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: canonical.last?.seq)
    #expect(try reader.readSettledHistory(validation: validation) == nil)
    #expect(try midTurnChunkCount(at: url) == 0)

    // The launch backfill (`AppStore.prepareSession`) rebuilds exactly when the read is nil.
    try TranscriptRenderIndex.rebuildSettledHistory(
      transcriptURL: url, events: canonical,
      policy: .init(minimumEvents: 100, maximumAge: 0, maximumEvents: 100, retryEvents: 50))
    let backfilled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(backfilled.watermarkSequence > 0)
    #expect(try midTurnChunkCount(at: url) > 0)

    // Once: the next launch finds a valid snapshot, so nothing rebuilds and the file is untouched.
    let before = try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url))
    let again = try #require(try reader.readSettledHistory(validation: validation))
    #expect(again.watermarkSequence == backfilled.watermarkSequence)
    #expect(try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url)) == before)
  }

  @Test func backfilledSnapshotLetsALiveWriterContinueAcrossARelaunch() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: 120, secondsPerEvent: 1), to: url, header: header)
    try TranscriptRenderIndex.rebuildSettledHistory(
      transcriptURL: url, events: canonical,
      policy: .init(minimumEvents: 40, maximumAge: 0, maximumEvents: 40, retryEvents: 20))
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let first = try #require(try reader.readSettledHistory(
      validation: try reader.validate(expectedLastSequence: canonical.last?.seq)))

    // Relaunch: the controller reopens the writer primed with its decoded history, then the
    // chat keeps running. The primed suffix must checkpoint across the relaunch boundary.
    let writer = try TranscriptWriter.appOwned(
      appendingTo: url, lastSeq: canonical.last!.seq, initialHistory: canonical)
    let more = openTurn(
      steps: 300, secondsPerEvent: 1, idPrefix: "relaunch-", startingAt: 10_000,
      withUserMessage: false)
    var all = canonical
    for event in more { all.append(try await writer.append(event)) }
    try await writer.close()

    let validation = try reader.validate(expectedLastSequence: all.last?.seq)
    let after = try #require(try reader.readSettledHistory(validation: validation))
    #expect(after.watermarkSequence > first.watermarkSequence)
    let tail = all.filter { $0.seq > after.watermarkSequence }
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(after)
    let seeded = projector.update(events: tail, worktreeRoot: nil)
    #expect(seeded.items == TranscriptProjection.items(all, worktreeRoot: nil).items)
  }

  // MARK: - Periodic snapshots

  @Test func aTurnYoungerThanTheThresholdTakesNoMidTurnSnapshot() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try await write(openTurn(steps: 400, secondsPerEvent: 0.1), to: url, header: header)
    #expect(try midTurnChunkCount(at: url) == 0)
  }

  @Test func aLongRunningTurnSnapshotsPeriodicallyThroughTheLiveWriter() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // Ten minutes of events with no turn boundary.
    let canonical = try await write(
      openTurn(steps: 150, secondsPerEvent: 1), to: url, header: header)
    #expect(try midTurnChunkCount(at: url) >= 1)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: canonical.last?.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(settled.watermarkSequence > 0)
    #expect(canonical.contains { event in
      if case .runFinished = event.kind { return true }
      return false
    } == false)
    expectSeededProjectionMatches(
      settled: settled, canonical: canonical,
      tailPrefix: canonical.filter { $0.seq > settled.watermarkSequence }.count)
  }

  @Test func aCompletedTurnChunkEncodesExactlyAsBefore() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var events = openTurn(steps: 3, secondsPerEvent: 1)
    events.append(event(.runFinished(RunFinished(outcome: .completed)), secondsIn: 99))
    let canonical = try await write(events, to: url, header: header)
    let text = String(
      decoding: try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url)),
      as: UTF8.self)
    // No `midTurn` key: existing sidecars and older readers see the same bytes as ever.
    #expect(!text.contains("midTurn"))
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settled = try #require(try reader.readSettledHistory(
      validation: try reader.validate(expectedLastSequence: canonical.last?.seq)))
    #expect(settled.watermarkSequence == canonical.last?.seq)
  }

  // MARK: - The 23k-event incident shape

  @Test func aTwentyThreeThousandEventTurnResumesFromABoundedTail() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // 23_001 events in one turn that never finishes, one second apart (~6.4 hours).
    let canonical = try await write(
      openTurn(steps: 5_750, secondsPerEvent: 1), to: url, header: header)
    #expect(canonical.count == 23_001)

    // Periodic snapshots kept the resume point near the live edge …
    #expect(try midTurnChunkCount(at: url) >= 10)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: canonical.last?.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    let tail = canonical.filter { $0.seq > settled.watermarkSequence }
    #expect(tail.count < 1_500)
    // The compact prefix covers everything before the tail (partial deltas collapse into one
    // finalized message each), so it is never larger than the events it replaced.
    #expect(settled.events.count <= canonical.count - tail.count)

    // … so projecting folds the tail only, and matches the whole-stream fold exactly.
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let seeded = projector.update(events: tail, worktreeRoot: "/tmp/wt")
    let reference = TranscriptProjection.items(canonical, worktreeRoot: "/tmp/wt")
    #expect(seeded.items == reference.items)
    #expect(projector.sealedEventCountForTesting <= tail.count)
    // Without a snapshot the unseeded projector must seal nearly all of the same stream.
    let cold = IncrementalTranscriptProjection()
    _ = cold.update(events: canonical, worktreeRoot: "/tmp/wt")
    #expect(cold.sealedEventCountForTesting >= canonical.count - 16)
    #expect(IncrementalTranscriptProjection.stableSealCount(of: canonical) >= canonical.count - 16)
  }

  // MARK: - Live-open read

  @Test func aRunningChatReadsItsSettledPrefixAgainstTheInMemoryHistory() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: 150, secondsPerEvent: 1), to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settled = try #require(try reader.readSettledHistory(coveredBy: canonical))
    #expect(settled.canonicalToolPayloadsHydrated)
    #expect(settled.watermarkSequence > 0)

    // A controller that is a few events ahead of the flushed sidecar still validates …
    var ahead = canonical
    ahead.append(AgentEvent(
      sessionID: canonical[0].sessionID, seq: canonical.last!.seq + 1,
      at: Self.base.addingTimeInterval(9_999), backend: .claudeCode, nativeType: "test",
      kind: .assistantText(TextChunk(messageID: "live", text: "…", isPartial: true))))
    #expect(try reader.readSettledHistory(coveredBy: ahead)?.watermarkSequence
      == settled.watermarkSequence)
    // … but history that does not contain the checkpoint's last event cannot be split there.
    let truncated = canonical.filter { $0.seq < settled.watermarkSequence }
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.readSettledHistory(coveredBy: truncated)
    }
    #expect(try reader.readSettledHistory(coveredBy: []) == nil)
  }
}
