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

  // MARK: - A sidecar covering a prefix of a longer history

  /// The Canary 1023 shape: a 40k-event running chat whose sidecars stop 10k events short of the
  /// canonical file (`settled_seed … outcome=invalid(…)`, then `settled_events=0` on every
  /// projection). The covered prefix is intact, so it seeds; the projector folds only the events
  /// after it, and the items are exactly a cold projection of the whole history.
  @Test func aSidecarCoveringThirtyThousandOfFortyThousandEventsSeedsItsPrefix() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // 30_001 events through the app writer: index and settled stream follow them …
    var all = try await write(
      openTurn(steps: 7_500, secondsPerEvent: 1), to: url, header: header)
    let coveredThrough = all.last!.seq
    // … then 10_000 more through a writer with no render index: the canonical file grows past
    // both sidecars, as it does under a writer that is ahead of them.
    let bare = try TranscriptWriter(appendingTo: url, lastSeq: coveredThrough)
    for event in openTurn(
      steps: 2_500, secondsPerEvent: 1, idPrefix: "later-", startingAt: 40_000,
      withUserMessage: false)
    {
      all.append(try await bare.append(event))
    }
    try await bare.close()
    #expect(all.count == 40_001)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    // The exact rule refuses this file outright …
    #expect(throws: TranscriptRenderIndex.IndexError.self) { _ = try reader.validate() }
    // … the running-chat rule seeds the covered prefix and says it is partial.
    let load = reader.loadSettledSeed(coveredBy: all)
    let settled = try #require(load.history)
    #expect(
      load.outcome
        == .used(
          settledEvents: settled.events.count,
          partial: TranscriptRenderIndex.partialCanonicalGrewReason))
    #expect(settled.watermarkSequence <= coveredThrough)
    #expect(settled.watermarkSequence >= coveredThrough - 2_000)

    let tail = all.filter { $0.seq > settled.watermarkSequence }
    #expect(tail.count <= 12_001)
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let seeded = projector.update(events: tail, worktreeRoot: "/tmp/wt")
    let cold = TranscriptProjection.items(all, worktreeRoot: "/tmp/wt")
    #expect(seeded.items == cold.items)
    #expect(seeded.lockLines == cold.lockLines)
    // The seeded work is bounded by the uncovered tail, not the whole history.
    #expect(projector.sealedEventCountForTesting <= tail.count)
  }

  /// The launch backfill can rebuild the settled stream under a live appender, which then keeps
  /// appending chunks that do not continue the rebuilt watermark. The continuous prefix seeds,
  /// and the seeded projection is still exactly the whole-stream fold at every tail prefix.
  @Test func aSecondWritersDiscontinuousChunksLeaveTheContinuousPrefixSeedable() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: 300, secondsPerEvent: 1), to: url, header: header)
    try TranscriptRenderIndex.rebuildSettledHistory(
      transcriptURL: url, events: canonical,
      policy: .init(minimumEvents: 40, maximumAge: 0, maximumEvents: 40, retryEvents: 20))
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let lines = try Data(contentsOf: settledURL)
      .split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    #expect(lines.count > 4)
    // Keep the header and the first three chunks, then a stale writer's chunk restarting at seq 1.
    var damaged = Data()
    for line in Array(lines.prefix(4)) + [lines[1]] + Array(lines.dropFirst(4)) {
      damaged.append(line)
      damaged.append(0x0A)
    }
    try damaged.write(to: settledURL)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let load = reader.loadSettledSeed(coveredBy: canonical)
    let settled = try #require(load.history)
    #expect(
      load.outcome
        == .used(
          settledEvents: settled.events.count,
          partial: TranscriptRenderIndex.partialChunkDiscontinuousReason))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let third = try decoder.decode(TranscriptRenderIndex.SettledTurn.self, from: lines[3])
    #expect(settled.watermarkSequence == third.upperSequence)
    let tailCount = canonical.filter { $0.seq > settled.watermarkSequence }.count
    for prefix in Set([0, 1, 4, tailCount / 2, tailCount]).sorted() {
      expectSeededProjectionMatches(settled: settled, canonical: canonical, tailPrefix: prefix)
    }
  }

  // MARK: - A rebuild never lands under a live appender

  private func fileNumber(_ url: URL) throws -> UInt {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require((attributes[.systemFileNumber] as? NSNumber)?.uintValue)
  }

  private func append(_ events: [AgentEvent], to writer: TranscriptWriter) async throws
    -> [AgentEvent]
  {
    var written: [AgentEvent] = []
    for event in events { written.append(try await writer.append(event)) }
    return written
  }

  /// A long open turn whose events are a hundredth of a second apart: the live writer has taken
  /// no checkpoint, so the settled stream is header-only and `readSettledHistory` is nil — the
  /// very condition under which `AppStore.prepareSession` rebuilds it.
  private let youngTurn = 250

  /// The dashboard's stale-cache repair runs `prepareSession` over running chats too. For a
  /// session with a live controller it refreshes the cache but must not swap either sidecar,
  /// and the writer must keep checkpointing into the very file it opened.
  @Test func aLaggingCacheRepairLeavesALiveSessionsSidecarsAlone() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let young = try await append(
      openTurn(steps: youngTurn, secondsPerEvent: 0.01), to: writer)
    try await writer.sync()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let indexURL = TranscriptRenderIndex.url(for: url)
    #expect(
      try reader.readSettledHistory(
        validation: try reader.validate(expectedLastSequence: young.last?.seq)) == nil)
    let settledBefore = try Data(contentsOf: settledURL)
    let indexBefore = try Data(contentsOf: indexURL)
    let settledNumber = try fileNumber(settledURL)
    let indexNumber = try fileNumber(indexURL)

    let prepared = await AppStore.prepareSessions(
      [(id: header.sessionID, path: url.path)], calendar: Calendar(identifier: .gregorian),
      sidecarRepairExempt: [header.sessionID])
    let session = try #require(prepared[header.sessionID])
    // The cache repair still got its numbers …
    #expect(session.events.map(\.seq) == young.map(\.seq))
    // … and neither sidecar was touched.
    #expect(try fileNumber(settledURL) == settledNumber)
    #expect(try fileNumber(indexURL) == indexNumber)
    #expect(try Data(contentsOf: settledURL) == settledBefore)
    #expect(try Data(contentsOf: indexURL) == indexBefore)

    // The turn keeps running: the writer's first checkpoint lands in the original settled file
    // and the whole stream stays seedable.
    let more = try await append(
      openTurn(
        steps: 50, secondsPerEvent: 1, idPrefix: "later-", startingAt: 10_000,
        withUserMessage: false),
      to: writer)
    try await writer.close()
    let all = young + more
    #expect(try fileNumber(settledURL) == settledNumber)
    let validation = try reader.validate(expectedLastSequence: all.last?.seq)
    let settled = try #require(try reader.readSettledHistory(validation: validation))
    #expect(settled.watermarkSequence > 0)
    let tailCount = all.filter { $0.seq > settled.watermarkSequence }.count
    for prefix in Set([0, 1, tailCount / 2, tailCount]).sorted() {
      expectSeededProjectionMatches(settled: settled, canonical: all, tailPrefix: prefix)
    }
  }

  /// A session nobody holds open (an archived chat, one the dashboard reads before its controller
  /// exists) still gets its sidecar backfilled by the same repair.
  @Test func aColdSessionStillGetsItsSettledSidecarRebuilt() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(
      openTurn(steps: youngTurn, secondsPerEvent: 0.01), to: url, header: header)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(
      try reader.readSettledHistory(
        validation: try reader.validate(expectedLastSequence: canonical.last?.seq)) == nil)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let indexURL = TranscriptRenderIndex.url(for: url)
    let settledNumber = try fileNumber(settledURL)
    let indexNumber = try fileNumber(indexURL)

    let prepared = await AppStore.prepareSessions(
      [(id: header.sessionID, path: url.path)], calendar: Calendar(identifier: .gregorian))
    #expect(prepared[header.sessionID]?.events.count == canonical.count)
    // The backfill replaced the settled file; the valid index was left in place.
    #expect(try fileNumber(settledURL) != settledNumber)
    #expect(try fileNumber(indexURL) == indexNumber)
  }

  /// The race the repair exemption cannot close by itself: a controller appears while a
  /// cold-path rebuild is already running. The rebuilt stream's watermark is ahead of where the
  /// live appender's chunks would start, so appending to the replaced path would leave every
  /// later chunk discontinuous. The appender must stop instead — leaving the rebuilt file
  /// exactly as it is (not appended to, not deleted) and the running-chat read rule intact.
  @Test func anAppenderWhoseFileWasRebuiltUnderItStopsAndLeavesTheNewFileAlone() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let young = try await append(
      openTurn(steps: youngTurn, secondsPerEvent: 0.01), to: writer)
    try await writer.sync()

    // The rebuild checkpoints eagerly, so the new stream has a watermark past event 1.
    try TranscriptRenderIndex.rebuildSettledHistory(
      transcriptURL: url, events: young,
      policy: .init(minimumEvents: 40, maximumAge: 0, maximumEvents: 40, retryEvents: 20))
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let rebuilt = try #require(
      try reader.readSettledHistory(
        validation: try reader.validate(expectedLastSequence: young.last?.seq)))
    #expect(rebuilt.watermarkSequence > 1)
    let rebuiltBytes = try Data(contentsOf: settledURL)
    let rebuiltNumber = try fileNumber(settledURL)

    // The live appender reaches a checkpoint (and keeps reaching them) after the swap.
    let more = try await append(
      openTurn(
        steps: 150, secondsPerEvent: 1, idPrefix: "later-", startingAt: 10_000,
        withUserMessage: false),
      to: writer)
    try await writer.sync()
    // A detached appender neither appends nor deletes on the durability point either.
    #expect(try Data(contentsOf: settledURL) == rebuiltBytes)
    try await writer.close()
    let all = young + more

    #expect(try fileNumber(settledURL) == rebuiltNumber)
    #expect(try Data(contentsOf: settledURL) == rebuiltBytes)

    // The new reader rule sees a continuous stream: nothing was said to be discontinuous.
    let load = reader.loadSettledSeed(coveredBy: all)
    let settled = try #require(load.history)
    guard case .used(_, let partial) = load.outcome else {
      Issue.record("expected a used seed, got \(load.outcome)")
      return
    }
    #expect(partial != TranscriptRenderIndex.partialChunkDiscontinuousReason)
    #expect(settled.watermarkSequence == rebuilt.watermarkSequence)
    let tailCount = all.filter { $0.seq > settled.watermarkSequence }.count
    for prefix in Set([0, 1, tailCount / 2, tailCount]).sorted() {
      expectSeededProjectionMatches(settled: settled, canonical: all, tailPrefix: prefix)
    }
  }

  // MARK: - A damaged sidecar is repaired before the appenders open, and only then

  /// `count` finished turns (prose, then `runFinished`), a second apart.
  private func finishedTurns(
    _ count: Int, startingAt start: TimeInterval = 0, idPrefix: String = ""
  ) -> [AgentEvent] {
    var clock = start
    func next(_ kind: AgentEvent.Kind) -> AgentEvent {
      defer { clock += 1 }
      return event(kind, secondsIn: clock)
    }
    var events: [AgentEvent] = []
    for turn in 0..<count {
      events.append(next(.userText(TextChunk(
        messageID: "\(idPrefix)u\(turn)", text: "go \(turn)", isPartial: false))))
      events.append(next(.assistantText(TextChunk(
        messageID: "\(idPrefix)a\(turn)", text: "done \(turn)", isPartial: false))))
      events.append(next(.runFinished(RunFinished(outcome: .completed))))
    }
    return events
  }

  /// A terminated line that is not a settled chunk: what a stream the writer did not produce
  /// looks like to the reader (`corrupt: invalid settled turn`), however it got there.
  private func damageSettledStream(of url: URL) throws {
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    var data = try Data(contentsOf: settledURL)
    data.append(Data("{\"damaged\":true}\n".utf8))
    try data.write(to: settledURL)
  }

  private func isDamaged(_ outcome: TranscriptRenderIndex.SettledSeedOutcome) -> Bool {
    TranscriptRenderIndex.isDamagedSeed(outcome)
  }

  /// The supervisor chat on Canary 1024: a settled stream that fails its read, found when the
  /// session is hydrated. The appender's strict reopen cannot use it and leaves it in place, so
  /// without the repair the damage outlived every refresh. Repaired before the writer opens, the
  /// appender continues the rebuilt file and the seeded projection is the cold one.
  @Test func aDamagedSidecarIsRebuiltBeforeTheAppendersOpenAndSeedsLikeACold() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try await write(finishedTurns(8), to: url, header: header)
    try damageSettledStream(of: url)
    let events = try TranscriptReader(url: url).read().events
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    #expect(isDamaged(reader.loadSettledSeed(coveredBy: events).outcome))

    // Without the repair: a writer opens, runs without a settled appender, and the damage stays.
    let unrepaired = try Data(contentsOf: settledURL)
    let bare = try TranscriptWriter.appOwned(
      appendingTo: url, lastSeq: events.last?.seq ?? 0, initialHistory: events)
    try await bare.close()
    #expect(try Data(contentsOf: settledURL) == unrepaired)

    let damagedNumber = try fileNumber(settledURL)
    let preparation = TranscriptRenderIndex.prepareSidecarsForAppender(
      transcriptURL: url, events: events, session: "repair-\(UUID().uuidString)")
    #expect(isDamaged(preparation.found))
    #expect(preparation.rebuilt)
    guard case .used(_, nil) = preparation.outcome else {
      Issue.record("expected a whole, used seed after the repair, got \(preparation.outcome)")
      return
    }
    #expect(try fileNumber(settledURL) != damagedNumber)

    // The writer opens on the rebuilt file and keeps extending it.
    let rebuiltNumber = try fileNumber(settledURL)
    let writer = try TranscriptWriter.appOwned(
      appendingTo: url, lastSeq: events.last?.seq ?? 0, initialHistory: events)
    let more = try await append(
      finishedTurns(3, startingAt: 10_000, idPrefix: "later-"), to: writer)
    try await writer.close()
    let all = events + more
    #expect(try fileNumber(settledURL) == rebuiltNumber)
    let load = reader.loadSettledSeed(coveredBy: all)
    let settled = try #require(load.history)
    #expect(load.outcome == .used(settledEvents: settled.events.count))
    #expect(settled.watermarkSequence == all.last?.seq)
    expectSeededProjectionMatches(settled: settled, canonical: all, tailPrefix: 0)
    // And it is the cold open's seed: the exact rule's read of the same file.
    let cold = try #require(
      try reader.readSettledHistory(validation: try reader.validate(expectedLastSequence: all.last?.seq)))
    #expect(cold.watermarkSequence == settled.watermarkSequence)
    #expect(cold.events.count == settled.events.count)
  }

  /// The sidecar is a cache: when even the rebuild cannot be made (the history in hand does not
  /// match the index), the unusable file is deleted rather than left to be re-read and re-logged.
  @Test func aRepairThatCannotRebuildDeletesTheDamagedStream() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(finishedTurns(5), to: url, header: header)
    try damageSettledStream(of: url)
    // A history missing its first turn: the index has records the array does not.
    let shortened = Array(canonical.dropFirst(3))
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let preparation = TranscriptRenderIndex.prepareSidecarsForAppender(
      transcriptURL: url, events: shortened, session: "repair-\(UUID().uuidString)")
    #expect(isDamaged(preparation.found))
    #expect(preparation.rebuilt)
    #expect(preparation.outcome == .missing)
    #expect(!FileManager.default.fileExists(atPath: settledURL.path))
  }

  /// A session with a live controller has its appenders open on both sidecars. Damage that shows
  /// up later is read, reported once, and left alone: a refresh never rebuilds, and the pinned
  /// appender keeps appending to the file it opened.
  @Test func aLiveSessionsDamagedSidecarIsNotRebuiltByALaterRefresh() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let first = try await append(finishedTurns(4), to: writer)
    try await writer.sync()
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    try damageSettledStream(of: url)
    let damaged = try Data(contentsOf: settledURL)
    let number = try fileNumber(settledURL)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let session = "live-\(UUID().uuidString)"
    var logged = 0
    for _ in 0..<5 {
      let load = reader.loadSettledSeed(coveredBy: first)
      #expect(load.history == nil)
      #expect(isDamaged(load.outcome))
      if TranscriptRenderIndex.logSeedOutcome(load.outcome, session: session, source: "live") {
        logged += 1
      }
    }
    #expect(logged == 1)
    #expect(try fileNumber(settledURL) == number)
    #expect(try Data(contentsOf: settledURL) == damaged)

    // The writer's next checkpoint still lands in the file it opened, not in a replacement.
    _ = try await append(finishedTurns(2, startingAt: 10_000, idPrefix: "later-"), to: writer)
    try await writer.close()
    #expect(try fileNumber(settledURL) == number)
    #expect(try Data(contentsOf: settledURL).starts(with: damaged))
  }
}

/// The same sequencing through the real hydration point: `AppStore.reconstructController` builds
/// the writer, so it is where a damaged settled sidecar has to be repaired.
@MainActor
@Suite(.serialized, .serializedHydrangeaNodeOverride, .isolatedContainerSettings)
struct HydrationSettledSidecarRepairTests {
  @Test func reconstructControllerRepairsADamagedSettledStreamBeforeItsWriterOpens() async throws {
    let fixture = try await AppStoreHydrangeaFixture()
    defer { fixture.cleanup() }
    let project = try #require(await fixture.store.addProject(
      name: "settled-repair", rootPath: fixture.repo.root, defaultBranch: "main"))
    let id = try await fixture.store.createSession(in: project, title: "repair", startRun: false)
    var session = try #require(try await fixture.database.loadSession(id: id))

    // Its own transcript, so no controller from `createSession` holds appenders on it.
    let base = Date(timeIntervalSince1970: 1_750_000_000)
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-hydration-repair-\(UUID().uuidString)/transcript.jsonl")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let header = SessionHeader(
      sessionID: id, backend: .claudeCode, worktree: "/tmp/wt", createdAt: base)
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for turn in 0..<6 {
      for kind in [
        AgentEvent.Kind.userText(TextChunk(messageID: "u\(turn)", text: "go", isPartial: false)),
        .assistantText(TextChunk(messageID: "a\(turn)", text: "done", isPartial: false)),
        .runFinished(RunFinished(outcome: .completed)),
      ] {
        _ = try await writer.append(AgentEvent(
          sessionID: id, seq: 0, at: base.addingTimeInterval(TimeInterval(turn)),
          backend: .claudeCode, nativeType: "test", kind: kind))
      }
    }
    try await writer.close()
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    var damaged = try Data(contentsOf: settledURL)
    damaged.append(Data("{\"damaged\":true}\n".utf8))
    try damaged.write(to: settledURL)
    let events = try TranscriptReader(url: url).read().events
    let before = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(TranscriptRenderIndex.isDamagedSeed(before.outcome))

    session.transcriptPath = url.path
    let controller = try #require(try fixture.store.reconstructController(
      for: session, in: project, events: events))
    await controller.shutdown()

    let after = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(after.history != nil)
    #expect(!TranscriptRenderIndex.isDamagedSeed(after.outcome))
  }
}
