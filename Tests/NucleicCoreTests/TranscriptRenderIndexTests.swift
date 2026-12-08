import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

@Suite struct TranscriptRenderIndexTests {
  private func event(_ kind: AgentEvent.Kind, seq: UInt64 = 0) -> AgentEvent {
    AgentEvent(
      sessionID: SessionID(rawValue: "index-session"), seq: seq,
      at: Date(timeIntervalSince1970: 1_750_000_000), backend: .claudeCode,
      nativeType: "test", kind: kind)
  }

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-index-tests-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: SessionID(rawValue: "index-session"), backend: .claudeCode,
      worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    return (url, header)
  }

  @Test func writerMaintainsBoundedIndexAndHydratesCanonicalRanges() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    let command = String(repeating: "echo x ", count: 1_000)
    let call = try await writer.append(
      event(
        .toolCallCompleted(
          ToolCall(
            toolCallID: "tool-1", name: "Bash", input: ["command": .string(command)]))))
    let largeResult = String(repeating: "r", count: 200_000) + "UNINDEXED-TAIL-SENTINEL"
    let result = try await writer.append(
      event(
        .toolResult(
          ToolResult(
            toolCallID: "tool-1", content: .string(largeResult), isError: false))))
    let reply = try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "reply", text: "Finished", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: 3)
    #expect(validation.header.schemaVersion == TranscriptRenderIndex.currentSchemaVersion)
    #expect(validation.header.transcriptID == header.sessionID)
    let batch = try reader.readReverseBatch(maximumRecords: 10)
    #expect(batch.nextByteOffset == nil)
    #expect(batch.records.map(\.sequence) == [1, 2, 3])

    let callRecord = try #require(batch.records.first { $0.sequence == call.seq })
    #expect(callRecord.kind == "toolCallCompleted")
    #expect(callRecord.toolCallID == "tool-1")
    #expect(callRecord.toolName == "Bash")
    #expect(callRecord.displayLabel == "hash")
    #expect(
      (callRecord.displayDetail?.utf8.count ?? 0)
        <= TranscriptRenderIndex.maximumDisplayDetailBytes)
    #expect(callRecord.payloadShape.kind == .object)
    #expect(callRecord.payloadShape.topLevelCount == 1)

    let resultRecord = try #require(batch.records.first { $0.sequence == result.seq })
    #expect(resultRecord.lifecycle.resultPresent)
    #expect(!resultRecord.lifecycle.isError)
    #expect(resultRecord.payloadShape.kind == .string)
    #expect(
      (resultRecord.plainTextExcerpt?.utf8.count ?? 0)
        <= TranscriptRenderIndex.maximumPlainTextExcerptBytes)
    #expect(try reader.hydrate(resultRecord) == result)
    #expect(try reader.hydrate(try #require(batch.records.last)) == reply)

    let preview = try reader.previewEvents(for: batch.records, validation: validation)
    guard case .toolResult(let previewResult) = preview[1].kind else {
      Issue.record("expected a tool-result preview skeleton")
      return
    }
    #expect(
      previewResult.content.stringValue?.utf8.count
        == TranscriptRenderIndex.maximumPlainTextExcerptBytes)
    #expect(preview[2] == reply)

    let canonicalBytes = try Data(contentsOf: url).count
    let indexData = try Data(contentsOf: TranscriptRenderIndex.url(for: url))
    #expect(indexData.count < canonicalBytes / 10)
    #expect(!String(decoding: indexData, as: UTF8.self).contains("UNINDEXED-TAIL-SENTINEL"))
  }

  @Test func reversePagingUsesIndexCursorsAndPreservesOrder() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for index in 1...23 {
      try await writer.append(
        event(
          .assistantText(
            TextChunk(
              messageID: "m\(index)", text: "event \(index)", isPartial: false))))
    }
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    _ = try reader.validate(expectedLastSequence: 23)
    var offset: Int?
    var reconstructed: [TranscriptRenderIndex.Record] = []
    var sizes: [Int] = []
    repeat {
      let page = try reader.readReverseBatch(
        beforeByteOffset: offset, maximumRecords: 5,
        maximumEncodedBytes: 1_000_000)
      sizes.append(page.records.count)
      reconstructed.insert(contentsOf: page.records, at: 0)
      offset = page.nextByteOffset
    } while offset != nil

    #expect(sizes == [5, 5, 5, 5, 3])
    #expect(reconstructed.map(\.sequence) == Array(1...23).map(UInt64.init))
  }

  @Test func staleIndexIsRejectedWhenCanonicalSizeChanges() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(
        .assistantText(
          TextChunk(
            messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    _ = try reader.validate(expectedLastSequence: 1)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(" \n".utf8))
    try handle.close()
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.validate(expectedLastSequence: 1)
    }
  }

  @Test func unsupportedSchemaAndCorruptRangesFailClosed() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    try await writer.append(
      event(.assistantText(TextChunk(messageID: "m", text: "hello", isPartial: false))))
    try await writer.close()

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let record = try #require(try reader.readReverseBatch().records.last)
    let indexURL = TranscriptRenderIndex.url(for: url)
    let original = String(decoding: try Data(contentsOf: indexURL), as: UTF8.self)
    let futureSchema = original.replacingOccurrences(
      of: "\"schemaVersion\":1", with: "\"schemaVersion\":999")
    try Data(futureSchema.utf8).write(to: indexURL, options: .atomic)
    #expect(throws: TranscriptRenderIndex.IndexError.unsupportedSchema(999)) {
      _ = try reader.validate(expectedLastSequence: 1)
    }

    let corruptRange = original.replacingOccurrences(
      of: "\"canonicalByteLength\":\(record.canonicalByteLength)",
      with: "\"canonicalByteLength\":-1")
    try Data(corruptRange.utf8).write(to: indexURL, options: .atomic)
    #expect(throws: TranscriptRenderIndex.IndexError.self) {
      _ = try reader.validate(expectedLastSequence: 1)
    }
  }

}

/// Incident S1, D7 at the hydrate seam: `prepareSession` loads the history around every kind of
/// damage, the render index it rebuilds has one record per event, the writer's tail repair makes
/// that index validate, and the next launch rebuilds the settled history.
@Suite struct TranscriptToleranceHydrateTests {
  enum Anomaly: String, CaseIterable, Sendable {
    case unknownKind, corruptLine, gluedEvent, tornTail, finalLineWithoutNewline

    var damagesTheTail: Bool { self == .tornTail || self == .finalLineWithoutNewline }
  }

  private let sid = SessionID(rawValue: "index-session")

  private var header: SessionHeader {
    SessionHeader(
      sessionID: sid, backend: .claudeCode, worktree: "/tmp/wt",
      createdAt: Date(timeIntervalSince1970: 1_750_000_000))
  }

  private func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
    AgentEvent(
      sessionID: sid, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000 + Double(seq)),
      backend: .claudeCode, nativeType: "test", kind: kind)
  }

  /// One complete turn: user prompt, reply, `runFinished`.
  private func turn(from seq: UInt64, _ label: String) -> [AgentEvent] {
    [
      event(seq, .userText(TextChunk(messageID: "u\(seq)", text: "ask \(label)", isPartial: false))),
      event(seq + 1, .assistantText(TextChunk(messageID: "a\(seq)", text: "turn \(label)", isPartial: false))),
      event(seq + 2, .runFinished(RunFinished(outcome: .completed))),
    ]
  }

  private func line(_ value: some Encodable) throws -> Data {
    try TranscriptRenderIndex.makeEncoder().encode(value)
  }

  private func lines(_ events: [AgentEvent]) throws -> Data {
    var out = Data()
    for event in events {
      out.append(try line(event))
      out.append(0x0A)
    }
    return out
  }

  /// Header and turn one (seq 1–3), the anomaly, then turn two. Returns the seqs a tolerant read
  /// must produce and the seq of the last `runFinished`.
  private func write(_ anomaly: Anomaly, to url: URL) throws -> (seqs: [UInt64], lastFinish: UInt64) {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var bytes = try line(header) + Data([0x0A]) + lines(turn(from: 1, "one"))
    switch anomaly {
    case .unknownKind:
      var future = try JSONSerialization.jsonObject(
        with: line(event(4, .note(NoteEvent(text: "x"))))) as! [String: Any]
      future["kind"] = ["type": "futureKind", "stepIndex": 0]
      bytes += try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
      bytes += try Data([0x0A]) + lines(turn(from: 5, "two"))
      return try finish(bytes, url, Array(1...7), 7)
    case .corruptLine:
      bytes += try Data("\u{0}\u{0}not an event\n".utf8) + lines(turn(from: 4, "two"))
      return try finish(bytes, url, Array(1...6), 6)
    case .gluedEvent:
      let lost = try line(event(4, .assistantText(TextChunk(messageID: "lost", text: "lost", isPartial: true))))
      bytes += try Data(lost.prefix(lost.count / 2)) + lines(turn(from: 4, "two"))
      return try finish(bytes, url, Array(1...6), 6)
    case .tornTail:
      let next = try line(event(7, .userText(TextChunk(messageID: "u7", text: "ask three", isPartial: false))))
      bytes += try lines(turn(from: 4, "two")) + Data(next.prefix(next.count - 9))
      return try finish(bytes, url, Array(1...6), 6)
    case .finalLineWithoutNewline:
      bytes += try lines(turn(from: 4, "two"))
      bytes.removeLast()
      return try finish(bytes, url, Array(1...6), 6)
    }
  }

  private func finish(
    _ bytes: Data, _ url: URL, _ seqs: [UInt64], _ lastFinish: UInt64
  ) throws -> (seqs: [UInt64], lastFinish: UInt64) {
    try bytes.write(to: url)
    return (seqs, lastFinish)
  }

  private func prepare(_ url: URL) async throws -> AppStore.PreparedSession {
    let pool = AppStore.SessionPreparationPool(
      items: [.init(id: sid, path: url.path)], calendar: Calendar(identifier: .gregorian))
    for await prepared in await pool.start() {
      await pool.release(prepared.id)
      return prepared
    }
    throw CocoaError(.fileReadUnknown)
  }

  private func url() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-tolerance-\(UUID().uuidString)/transcript.jsonl")
  }

  @Test func anUndecodableHeaderIsAFaultNotAnEmptyHistory() async throws {
    let url = url()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let bytes = Data("{\"sessionID\":42}\n".utf8) + (try lines(turn(from: 1, "one")))
    try bytes.write(to: url)

    let prepared = try await prepare(url)
    #expect(prepared.events.isEmpty)
    guard case .headerCorrupt = prepared.storageFault else {
      Issue.record("expected headerCorrupt, got \(String(describing: prepared.storageFault))")
      return
    }
    #expect(try Data(contentsOf: url) == bytes)
    // Nothing to index: no sidecar is built over a file whose header does not decode.
    #expect(!FileManager.default.fileExists(atPath: TranscriptRenderIndex.url(for: url).path))
  }

  // MARK: - Through AppStore

  /// One persisted chat whose transcript bytes `transcriptBytes` builds from the chat's id,
  /// hydrated by an `AppStore` over a writable data root.
  @MainActor private func store(
    lastSeq: UInt64, transcriptBytes: (SessionID) throws -> Data
  ) async throws -> (root: URL, store: AppStore, id: SessionID, transcript: URL, bytes: Data) {
    TestProcessGuards.install()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-tolerance-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let project = Project(name: "Tolerance fixture", rootPath: root.path, defaultBranch: "main")
    let id = SessionID.generate()
    let transcript = root.appendingPathComponent("sessions/\(id.rawValue)/transcript.jsonl")
    try FileManager.default.createDirectory(
      at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    let bytes = try transcriptBytes(id)
    try bytes.write(to: transcript)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let path = root.appendingPathComponent("nucleic.sqlite").path
    do {
      let seed = try GRDBMetadataStore(path: path)
      try await seed.saveProject(project)
      try await seed.saveSession(Session(id: id, projectID: project.id,
        backend: .claudeCode, title: "Damaged chat", status: .awaitingInput,
        lastSeq: lastSeq, transcriptPath: transcript.path, createdAt: date, updatedAt: date))
    }
    let database = try GRDBMetadataStore(path: path)
    let store = AppStore(database: database, worktrees: GitWorktreeManager(),
      transcriptsDir: root.appendingPathComponent("sessions")) { _ in
      ScriptedBackend { _, _ in }
    }
    await store.loadProjects()
    await store.loadSessions(deferringStartupMaintenance: true)
    return (root, store, id, transcript, bytes)
  }

  private func sessionLines(_ id: SessionID, header: Bool = true) throws -> Data {
    var out = Data()
    if header {
      out += try line(SessionHeader(
        sessionID: id, backend: .claudeCode, worktree: "/tmp/wt",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))) + Data([0x0A])
    }
    for seq in UInt64(1)...3 {
      out += try line(AgentEvent(
        sessionID: id, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
        backend: .claudeCode, nativeType: nil,
        kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "history \(seq)", isPartial: false))))
      out.append(0x0A)
    }
    return out
  }

  @Test @MainActor func aTornTailIsRepairedAtHydrateAndTheHistoryKept() async throws {
    let torn = Data(#"{"at":"2023-11-14T22:13:20Z","backend":"claudeCode","kind":{"messag"#.utf8)
    // The row counted the torn event (seq 4), so numbering must continue after it.
    let f = try await store(lastSeq: 4) { id in try sessionLines(id) + torn }
    defer { try? FileManager.default.removeItem(at: f.root) }
    let complete = f.bytes.prefix(f.bytes.count - torn.count)

    let history = await f.store.liveTranscript(f.id)
    #expect(history.map(\.seq) == [1, 2, 3])
    #expect(f.store.hasControllerForTesting(f.id))
    #expect(!f.store.storageQuarantinedSessions.contains(f.id))
    // The writer truncated to the last complete line and kept the torn bytes beside it.
    #expect(try Data(contentsOf: f.transcript) == complete)
    let dir = f.transcript.deletingLastPathComponent()
    let saved = try FileManager.default.contentsOfDirectory(atPath: dir.path)
      .filter { $0.hasPrefix("transcript.torn-\(complete.count)-") }
    #expect(saved.count == 1)
    if let name = saved.first {
      #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == torn)
    }
    // The sidecar prepareSession rebuilt validates against the repaired size; the appender
    // expects the row's seq, so it re-derives on the next launch rather than mis-numbering.
    #expect(try TranscriptReader(url: f.transcript).readWithReport().report.isClean)
  }
}

/// The typed outcome of a running chat's settled-seed load (`Reader.loadSettledSeed`): each way a
/// chat can end up with `settled_events=0` has its own fixture, so a soak log names the cause.
/// `debugSuppressed` is produced by the view layer (advanced detail withholds the seed), not by
/// the reader, so it is only checked for its rendering here.
@Suite struct SettledSeedOutcomeTests {
  private func event(_ kind: AgentEvent.Kind) -> AgentEvent {
    AgentEvent(
      sessionID: SessionID(rawValue: "index-session"), seq: 0,
      at: Date(timeIntervalSince1970: 1_750_000_000), backend: .claudeCode,
      nativeType: "test", kind: kind)
  }

  private func fixture() -> (url: URL, header: SessionHeader) {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-seed-outcome-\(UUID().uuidString)/transcript.jsonl")
    let header = SessionHeader(
      sessionID: SessionID(rawValue: "index-session"), backend: .claudeCode,
      worktree: "/tmp/wt", createdAt: Date(timeIntervalSince1970: 1_750_000_000))
    return (url, header)
  }

  /// Two finished turns, flushed with their sidecars; returns the canonical events.
  private func writeSettledTranscript(to url: URL, header: SessionHeader) async throws
    -> [AgentEvent]
  {
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    for label in ["one", "two"] {
      try await writer.append(
        event(.assistantText(TextChunk(messageID: label, text: "turn \(label)", isPartial: false))))
      try await writer.append(event(.runFinished(RunFinished(outcome: .completed))))
    }
    try await writer.sync()
    try await writer.close()
    return try TranscriptReader(url: url).read().events
  }

  @Test func aCorruptSettledStreamIsInvalid() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let events = try await writeSettledTranscript(to: url, header: header)
    try Data("not a header\n".utf8).write(to: TranscriptRenderIndex.settledHistoryURL(for: url))
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
    #expect(load.history == nil)
    guard case .invalid(let reason) = load.outcome else {
      Issue.record("expected invalid, got \(load.outcome)")
      return
    }
    #expect(reason.contains("corrupt"))
  }

  // MARK: - A known-bad sidecar is neither re-read nor re-logged

  private func fileNumber(_ url: URL) throws -> UInt {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require((attributes[.systemFileNumber] as? NSNumber)?.uintValue)
  }
}
