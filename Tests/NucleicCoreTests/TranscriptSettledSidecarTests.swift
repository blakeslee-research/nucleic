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

  /// Rewrites every chunk's events with `transform`, keeping the header line and each chunk's
  /// range and byte watermarks: the shape of a file an older build wrote.
  private func rewriteChunks(
    at url: URL,
    _ transform: (TranscriptRenderIndex.SettledTurn) -> [AgentEvent]
  ) throws {
    let settledURL = TranscriptRenderIndex.settledHistoryURL(for: url)
    let text = String(decoding: try Data(contentsOf: settledURL), as: UTF8.self)
    let header = try #require(text.split(separator: "\n", omittingEmptySubsequences: false).first)
    let encoder = TranscriptRenderIndex.makeEncoder()
    var out = Data((String(header) + "\n").utf8)
    for chunk in try settledChunks(at: url) {
      let rewritten = TranscriptRenderIndex.SettledTurn(
        lowerSequence: chunk.lowerSequence, upperSequence: chunk.upperSequence,
        canonicalByteEndOffset: chunk.canonicalByteEndOffset,
        renderIndexByteEndOffset: chunk.renderIndexByteEndOffset,
        events: transform(chunk), midTurn: chunk.midTurn)
      out.append(try encoder.encode(rewritten))
      out.append(0x0A)
    }
    try out.write(to: settledURL)
  }

  /// The file Canary 1025 wrote: a completed-turn chunk without its terminal event whenever the
  /// turn ended waiting on a watch.
  private func dropWaitingTerminals(at url: URL) throws {
    try rewriteChunks(at: url) { chunk in
      chunk.events.filter { event in
        guard event.seq == chunk.upperSequence, case .runFinished(let finished) = event.kind
        else { return true }
        return !finished.waitingOnBackground
      }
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

  @Test func aRebuildFromAMonitorArmedTranscriptValidates() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try TranscriptRenderIndex.invalidateSettledHistory(for: url)
    #expect(try validatedHistory(at: url, last: canonical.last?.seq) == nil)

    try TranscriptRenderIndex.rebuildSettledHistory(transcriptURL: url, events: canonical)
    let settled = try #require(try validatedHistory(at: url, last: canonical.last?.seq))
    #expect(settled.watermarkSequence == canonical.last?.seq)
    expectSeededProjectionMatches(settled: settled, canonical: canonical)

    // And through the repair path's own seed load: used, whole, nothing partial.
    let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: canonical)
    #expect(load.outcome == .used(settledEvents: settled.events.count))
  }

  // MARK: - The reader names what is wrong

  @Test func aMissingTerminalEventIsNamedWithItsSeqAndChunkRange() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try dropWaitingTerminals(at: url)

    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let outcome = reader.loadSettledSeed(coveredBy: canonical).outcome
    guard case .invalid(let reason) = outcome else {
      Issue.record("expected an invalid seed, got \(outcome)")
      return
    }
    #expect(reason.hasPrefix("corrupt: settled event lies outside its canonical sequence range"))
    // Turn 1 is the first chunk read: [1, 4], and its terminal (seq 4) is the missing event.
    #expect(reason.contains("reason=missing_terminal_run_finished"))
    #expect(reason.contains("seq=4"))
    #expect(reason.contains("chunk=[1, 4]"))
    #expect(reason.contains("last_compact_seq=3"))
    #expect(TranscriptRenderIndex.isDamagedSeed(outcome))
  }

  @Test func aForeignSessionEventIsNamedAsSuch() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try rewriteChunks(at: url) { chunk in
      chunk.events.map { event in
        guard event.seq == 2 else { return event }
        return AgentEvent(
          sessionID: SessionID(rawValue: "someone-else"), seq: event.seq, at: event.at,
          backend: event.backend, nativeType: event.nativeType, kind: event.kind)
      }
    }
    let outcome = TranscriptRenderIndex.Reader(transcriptURL: url)
      .loadSettledSeed(coveredBy: canonical).outcome
    guard case .invalid(let reason) = outcome else {
      Issue.record("expected an invalid seed, got \(outcome)")
      return
    }
    #expect(reason.contains("reason=foreign_session"))
    #expect(reason.contains("seq=2"))
    #expect(reason.contains("chunk=[1, 4]"))
    #expect(reason.contains("session=someone-else"))
  }

  @Test func anEventOutsideItsChunksRangeIsNamedAsSuch() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try rewriteChunks(at: url) { chunk in
      chunk.events.map { event in
        guard event.seq == 2 else { return event }
        return AgentEvent(
          sessionID: event.sessionID, seq: 99, at: event.at, backend: event.backend,
          nativeType: event.nativeType, kind: event.kind)
      }
    }
    let outcome = TranscriptRenderIndex.Reader(transcriptURL: url)
      .loadSettledSeed(coveredBy: canonical).outcome
    guard case .invalid(let reason) = outcome else {
      Issue.record("expected an invalid seed, got \(outcome)")
      return
    }
    #expect(reason.contains("reason=seq_out_of_range"))
    #expect(reason.contains("seq=99"))
    #expect(reason.contains("chunk=[1, 4]"))
  }

  // MARK: - Files already written that way heal

  @Test func aSidecarWrittenWithoutItsWaitingTerminalHealsOnHydration() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try dropWaitingTerminals(at: url)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    #expect(TranscriptRenderIndex.isDamagedSeed(reader.loadSettledSeed(coveredBy: canonical).outcome))

    let preparation = TranscriptRenderIndex.prepareSidecarsForAppender(
      transcriptURL: url, events: canonical, session: "heal-\(UUID().uuidString)")
    #expect(TranscriptRenderIndex.isDamagedSeed(preparation.found))
    #expect(preparation.rebuilt)
    // The point of the fix: the rebuild now validates, so found != now.
    let reloaded = try #require(reader.loadSettledSeed(coveredBy: canonical).history)
    #expect(preparation.outcome == .used(settledEvents: reloaded.events.count))
    let settled = try #require(try validatedHistory(at: url, last: canonical.last?.seq))
    #expect(settled.watermarkSequence == canonical.last?.seq)
    expectSeededProjectionMatches(settled: settled, canonical: canonical)

    // The next hydration finds a valid file and leaves it alone.
    let before = try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url))
    let again = TranscriptRenderIndex.prepareSidecarsForAppender(
      transcriptURL: url, events: canonical, session: "heal-\(UUID().uuidString)")
    #expect(!again.rebuilt)
    #expect(try Data(contentsOf: TranscriptRenderIndex.settledHistoryURL(for: url)) == before)
  }

  @Test func theOffMainRepairHealsTheSameFileAndReturnsTheSameResult() async throws {
    let (url, header) = fixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canonical = try await write(monitorArmedTurns(), to: url, header: header)
    try dropWaitingTerminals(at: url)

    let preparation = await TranscriptRenderIndex.prepareSidecarsForAppenderOffMain(
      transcriptURL: url, events: canonical, session: "heal-\(UUID().uuidString)")
    #expect(TranscriptRenderIndex.isDamagedSeed(preparation.found))
    #expect(preparation.rebuilt)
    guard case .used(_, nil) = preparation.outcome else {
      Issue.record("expected a whole, used seed after the repair, got \(preparation.outcome)")
      return
    }
    #expect(try validatedHistory(at: url, last: canonical.last?.seq) != nil)
  }

  // MARK: - Single flight

  @Test func identicalRebuildRequestsRunOnceAndShareTheResult() async throws {
    let flights = TranscriptRenderIndex.RebuildFlights()
    let key = "settled:/tmp/single-flight-\(UUID().uuidString)"
    let callers = 6
    let counter = Counter()
    let results = Results()
    let group = DispatchGroup()
    for _ in 0..<callers {
      group.enter()
      Thread.detachNewThread {
        defer { group.leave() }
        let ran = (try? flights.run(key: key, signature: "10:10") {
          counter.increment()
          // Hold the flight until every other caller is parked on it (bounded).
          let deadline = Date().addingTimeInterval(10)
          while flights.waiterCount(forKey: key) < callers - 1, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.002)
          }
        }) ?? false
        results.record(ran)
      }
    }
    await withCheckedContinuation { continuation in
      group.notify(queue: .global()) { continuation.resume() }
    }
    #expect(counter.value == 1)
    #expect(results.ran == 1)
    #expect(results.joined == callers - 1)
  }

  @Test func aDifferentRebuildRequestWaitsForTheOneInFlightThenRunsItsOwn() async throws {
    let flights = TranscriptRenderIndex.RebuildFlights()
    let key = "settled:/tmp/single-flight-\(UUID().uuidString)"
    let order = Results()
    let group = DispatchGroup()
    group.enter()
    Thread.detachNewThread {
      defer { group.leave() }
      _ = try? flights.run(key: key, signature: "short") {
        let deadline = Date().addingTimeInterval(10)
        while flights.waiterCount(forKey: key) < 1, Date() < deadline {
          Thread.sleep(forTimeInterval: 0.002)
        }
        order.note("short")
      }
    }
    // Only start the second once the first is in flight.
    try await Task.sleep(nanoseconds: 50_000_000)
    group.enter()
    Thread.detachNewThread {
      defer { group.leave() }
      let ran = (try? flights.run(key: key, signature: "long") { order.note("long") }) ?? false
      order.record(ran)
    }
    await withCheckedContinuation { continuation in
      group.notify(queue: .global()) { continuation.resume() }
    }
    #expect(order.notes == ["short", "long"])
    #expect(order.ran == 1)
  }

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

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.lock(); count += 1; lock.unlock() }
  var value: Int { lock.lock(); defer { lock.unlock() }; return count }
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

/// `installPreparedSession` awaits the off-main sidecar preparation before the controller exists.
/// At launch the startup stream and the selected-chat waiter both receive the same prepared value;
/// the one that consumes the startup entry suspends in that preparation, and the other used to give
/// up with no controller (so `send` dropped the message) or prepare a second time under the first
/// install's appender. These hold the first install inside the preparation and add a second caller.
@Suite @MainActor struct InstallPreparedSessionSingleFlightTests {
  private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if isOpen { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
      isOpen = true
      for waiter in waiters { waiter.resume() }
      waiters = []
    }
  }

  @Test func concurrentCallersDuringStartupHydrationBothGetTheControllerAndPrepareOnce() async throws {
    TestProcessGuards.install()
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("nucleic-install-once-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let project = Project(name: "Install once", rootPath: root.path, defaultBranch: "main")
    let id = SessionID.generate()
    let transcript = root.appendingPathComponent("sessions/\(id.rawValue)/transcript.jsonl")
    let writer = try TranscriptWriter.appOwned(
      url: transcript,
      header: SessionHeader(sessionID: id, backend: .claudeCode, worktree: "/tmp/wt", createdAt: date))
    for index in 1...3 {
      _ = try await writer.append(AgentEvent(
        sessionID: id, seq: 0, at: date, backend: .claudeCode, nativeType: "test",
        kind: .assistantText(TextChunk(messageID: "m\(index)", text: "history \(index)", isPartial: false))))
    }
    try await writer.close()

    let path = root.appendingPathComponent("nucleic.sqlite").path
    do {
      let seed = try GRDBMetadataStore(path: path)
      try await seed.saveProject(project)
      // Mid-run when the app quit: recovery is eager, so startup hydration owns this chat.
      try await seed.saveSession(Session(
        id: id, projectID: project.id, backend: .claudeCode, title: "Interrupted chat",
        status: .running, lastSeq: 3, transcriptPath: transcript.path, createdAt: date,
        updatedAt: date))
    }
    let store = AppStore(
      database: try GRDBMetadataStore(path: path), worktrees: GitWorktreeManager(),
      transcriptsDir: root.appendingPathComponent("sessions")) { _ in
      ScriptedBackend { _, _ in }
    }
    await store.loadProjects()

    let gate = Gate()
    store.sidecarPreparationGateForTesting = { await gate.wait() }
    let load = Task { @MainActor in await store.loadSessions(deferringStartupMaintenance: true) }

    // The first install is now inside the preparation, the startup entry already consumed.
    var polls = 0
    while store.sidecarPreparationCountForTesting == 0, polls < 2_000 {
      try await Task.sleep(nanoseconds: 5_000_000)
      polls += 1
    }
    #expect(store.sidecarPreparationCountForTesting == 1)
    #expect(!store.hasControllerForTesting(id))

    async let first = store.liveTranscript(id)
    async let second = store.liveTranscript(id)
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(store.sidecarPreparationCountForTesting == 1, "a second caller must not prepare again")

    await gate.open()
    let (a, b) = await (first, second)
    await load.value

    #expect(a.count == 3 && b.count == 3, "both callers got the controller's history")
    #expect(store.hasControllerForTesting(id))
    #expect(store.sidecarPreparationCountForTesting == 1)
  }
}
