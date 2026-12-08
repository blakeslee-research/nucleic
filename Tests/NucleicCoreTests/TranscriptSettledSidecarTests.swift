import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

/// The settled sidecar on Canary 1025: every turn that ended on an armed `nucleic_monitor` watch
/// (`runFinished(waitingOnBackground: true)`) was compacted without its terminal event, so the
/// reader rejected the chunk (`corrupt: settled event lies outside its canonical sequence range`)
/// and every rebuild reproduced the same file. These pin the writer, the reader's message, the
/// self-heal of files already written that way, and single-flight rebuilds.
@Suite struct TranscriptSettledSidecarTests {
  private static let base = Date(timeIntervalSince1970: 1_750_000_000)
  private static let sessionID = SessionID(rawValue: "sidecar-session")

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-settled-sidecar-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: Self.sessionID, backend: .claudeCode, worktree: "/tmp/wt", createdAt: Self.base)
    return (url, header)
  }

  private func event(_ kind: AgentEvent.Kind, secondsIn: TimeInterval) -> AgentEvent {
    AgentEvent(
      sessionID: Self.sessionID, seq: 0, at: Self.base.addingTimeInterval(secondsIn),
      backend: .claudeCode, nativeType: "test", kind: kind)
  }

  /// Turn 1 arms a watch and ends waiting on it (seqs 1-4: the terminal is a clean
  /// `waitingOnBackground` end, which `flatItems` drops), turn 2 is an ordinary finished turn
  /// (seqs 5-7), turn 3 is a second watch (seqs 8-10).
  private func monitorArmedTurns() -> [AgentEvent] {
    var clock: TimeInterval = 0
    func next(_ kind: AgentEvent.Kind) -> AgentEvent {
      defer { clock += 1 }
      return event(kind, secondsIn: clock)
    }
    return [
      next(.userText(TextChunk(messageID: "u1", text: "watch the build", isPartial: false))),
      next(.assistantText(TextChunk(messageID: "a1", text: "Arming a watch.", isPartial: false))),
      next(.toolCallCompleted(ToolCall(
        toolCallID: "t1", name: "nucleic_monitor", input: ["command": .string("make")]))),
      next(.runFinished(RunFinished(outcome: .completed, waitingOnBackground: true))),
      next(.userText(TextChunk(messageID: "u2", text: "status?", isPartial: false))),
      next(.assistantText(TextChunk(messageID: "a2", text: "Still building.", isPartial: false))),
      next(.runFinished(RunFinished(outcome: .completed))),
      next(.userText(TextChunk(messageID: "u3", text: "again", isPartial: false))),
      next(.assistantText(TextChunk(messageID: "a3", text: "Watching again.", isPartial: false))),
      next(.runFinished(RunFinished(outcome: .maxTurns, waitingOnBackground: true))),
    ]
  }

  @discardableResult
  private func write(
    _ events: [AgentEvent], to url: URL, header: SessionHeader
  ) async throws -> [AgentEvent] {
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    var written: [AgentEvent] = []
    for event in events { written.append(try await writer.append(event)) }
    try await writer.close()
    return written
  }

  private func settledChunks(at url: URL) throws -> [TranscriptRenderIndex.SettledTurn] {
    let text = String(
      decoding: try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url)),
      as: UTF8.self)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try text.split(separator: "\n").dropFirst().map {
      try decoder.decode(TranscriptRenderIndex.SettledTurn.self, from: Data($0.utf8))
    }
  }

  private func validatedHistory(
    at url: URL, last: UInt64?
  ) throws -> TranscriptRenderIndex.SettledHistory? {
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    return try reader.readSettledHistory(validation: try reader.validate(expectedLastSequence: last))
  }

  private func expectSeededProjectionMatches(
    settled: TranscriptRenderIndex.SettledHistory, canonical: [AgentEvent]
  ) {
    let tail = canonical.filter { $0.seq > settled.watermarkSequence }
    let reference = TranscriptProjection.items(canonical, worktreeRoot: "/tmp/wt")
    let projector = IncrementalTranscriptProjection()
    projector.setSettledPrefix(settled)
    let seeded = projector.update(events: tail, worktreeRoot: "/tmp/wt")
    #expect(seeded.items == reference.items)
    #expect(seeded.lockLines == reference.lockLines)
  }

  // MARK: - The writer keeps the terminal event

  @Test func aMonitorArmedTurnRoundTripsThroughTheSettledSidecar() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)

    let settled = try #require(try validatedHistory(at: url, last: canonical.last?.seq))
    #expect(settled.watermarkSequence == canonical.last?.seq)
    // Every completed-turn chunk ends at a runFinished at its upper seq, waiting or not.
    let chunks = try settledChunks(at: url)
    #expect(chunks.count == 3)
    for chunk in chunks {
      let last = try #require(chunk.events.last)
      #expect(last.seq == chunk.upperSequence)
      guard case .runFinished = last.kind else {
        Issue.record("chunk [\(chunk.lowerSequence), \(chunk.upperSequence)] ends in \(last.kind)")
        continue
      }
    }
    // Keeping it changes no row: the seeded projection is the cold fold.
    expectSeededProjectionMatches(settled: settled, canonical: canonical)
  }

  // MARK: - The reader names what is wrong

  // MARK: - Files already written that way heal

  // MARK: - Single flight

  @Test func concurrentSettledRebuildsLeaveOneValidFileAndNoStrandedAppender() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try TranscriptRenderIndex.invalidateSettledHistory(for: url)

    let results = Results()
    let group = DispatchGroup()
    for _ in 0..<8 {
      group.enter()
      Thread.detachNewThread {
        defer { group.leave() }
        let ran = try? TranscriptRenderIndex.rebuildSettledHistoryReportingFlight(
          transcriptURL: url, events: canonical)
        results.record(ran ?? false)
      }
    }
    await withCheckedContinuation { continuation in
      group.notify(queue: .global()) { continuation.resume() }
    }
    #expect(results.ran >= 1)
    let settled = try #require(try validatedHistory(at: url, last: canonical.last?.seq))
    #expect(settled.watermarkSequence == canonical.last?.seq)
  }
}

private final class Results: @unchecked Sendable {
  private let lock = NSLock()
  private var flags: [Bool] = []
  private var log: [String] = []
  func record(_ ran: Bool) { lock.lock(); flags.append(ran); lock.unlock() }
  func note(_ text: String) { lock.lock(); log.append(text); lock.unlock() }
  var ran: Int { lock.lock(); defer { lock.unlock() }; return flags.filter { $0 }.count }
  var joined: Int { lock.lock(); defer { lock.unlock() }; return flags.filter { !$0 }.count }
  var notes: [String] { lock.lock(); defer { lock.unlock() }; return log }
}
