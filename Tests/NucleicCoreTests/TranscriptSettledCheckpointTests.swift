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

  // MARK: - Backfill

  // MARK: - Periodic snapshots

  // MARK: - The 23k-event incident shape

  // MARK: - Live-open read

  // MARK: - A sidecar covering a prefix of a longer history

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

}

/// The same sequencing through the real hydration point: `AppStore.reconstructController` builds
/// the writer, so it is where a damaged settled sidecar has to be repaired.
@MainActor
@Suite(.serialized, .serializedHydrangeaNodeOverride, .isolatedContainerSettings)
struct HydrationSettledSidecarRepairTests {
}
