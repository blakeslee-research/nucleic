import Foundation
import Testing
import HydrangeaCore

@_spi(HostSafety) @testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

/// The side files beside a session's transcript (`transcript.render-index.jsonl`,
/// `transcript.render-settled.jsonl`) live in a directory a shared container can write: any entry
/// there can become a link to a file of the user, a FIFO, a directory or a huge file at any time.
/// These pin that the app never opens, reads, appends to, creates or removes such an entry in a way
/// that follows the link, blocks, or writes through it. Every sentinel is built at run time; every
/// wait is a bounded condition; every FIFO case runs under a time limit and is released by opening
/// the other end.
@Suite struct TranscriptSideFileNoFollowTests {
  // MARK: - Fixtures

  /// What a hostile container can put at a name.
  enum EntryKind: String, CaseIterable, Sendable {
    /// A link to a sentinel file outside the session directory.
    case link
    /// A link to a name that does not exist (its target must never be created).
    case dangling
    case fifo
    /// A directory holding one file.
    case directory
    /// A regular file larger than the side-file limit (sparse).
    case oversized
    /// Another regular file (a different inode).
    case regular
  }

  enum Side: String, CaseIterable, Sendable {
    case index
    case settled

    func url(for transcriptURL: URL) -> URL {
      switch self {
      case .index: TranscriptRenderIndex.url(for: transcriptURL)
      case .settled: TranscriptRenderIndex.settledHistoryURL(for: transcriptURL)
      }
    }
  }

  static let unitKinds: [EntryKind] = [.link, .dangling, .fifo, .directory, .regular]
  struct Snapshot: Equatable {
    let bytes: Data
    let size: UInt64
    let modified: Date

    init(_ url: URL) throws {
      bytes = try Data(contentsOf: url)
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
      modified = (attributes[.modificationDate] as? Date) ?? .distantPast
    }
  }

  /// A temp directory with `outside/sentinel.txt` (a file "of the user") and `session/`.
  final class Scratch {
    let root: URL
    let session: URL
    let sentinel: URL
    let danglingTarget: URL
    private(set) var original: Snapshot

    init(sentinelContents: Data = Data("SENTINEL: a start-up file of the user\n".utf8)) throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("nucleic-sidefile-\(UUID().uuidString)")
      let outside = root.appendingPathComponent("outside")
      let session = root.appendingPathComponent("session")
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
      self.root = root
      self.session = session
      self.sentinel = outside.appendingPathComponent("sentinel.txt")
      self.danglingTarget = outside.appendingPathComponent("never-created.txt")
      try sentinelContents.write(to: sentinel)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
        ofItemAtPath: sentinel.path)
      self.original = try Snapshot(sentinel)
    }

    /// Replaces the sentinel's bytes (its modification time is reset to the old date).
    func resetSentinel(_ contents: Data) throws {
      try contents.write(to: sentinel)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
        ofItemAtPath: sentinel.path)
      original = try Snapshot(sentinel)
    }

    func expectSentinelUntouched(sourceLocation: SourceLocation = #_sourceLocation) throws {
      let now = try Snapshot(sentinel)
      #expect(now.bytes == original.bytes, "sentinel bytes changed", sourceLocation: sourceLocation)
      #expect(now.size == original.size, "sentinel size changed", sourceLocation: sourceLocation)
      #expect(
        now.modified == original.modified, "sentinel modification time changed",
        sourceLocation: sourceLocation)
      #expect(
        !FileManager.default.fileExists(atPath: danglingTarget.path),
        "a dangling link's target was created", sourceLocation: sourceLocation)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  static let decoy = Data("DECOY: another regular file\n".utf8)

  /// Puts `kind` at `url`. The entry already there is removed, or with `preserve` moved aside
  /// (so its inode stays allocated and a new regular file cannot reuse the number).
  static func plant(
    _ kind: EntryKind, at url: URL, scratch: Scratch, preserve: Bool = false
  ) throws {
    let manager = FileManager.default
    if preserve, manager.fileExists(atPath: url.path) {
      try manager.moveItem(at: url, to: url.appendingPathExtension("original"))
    } else {
      try? manager.removeItem(at: url)
    }
    switch kind {
    case .link:
      try manager.createSymbolicLink(at: url, withDestinationURL: scratch.sentinel)
    case .dangling:
      try manager.createSymbolicLink(at: url, withDestinationURL: scratch.danglingTarget)
    case .fifo:
      #expect(mkfifo(url.path, 0o600) == 0)
    case .directory:
      try manager.createDirectory(at: url, withIntermediateDirectories: false)
      try Data("inner".utf8).write(to: url.appendingPathComponent("inner.txt"))
    case .oversized:
      #expect(manager.createFile(atPath: url.path, contents: nil))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(TranscriptRenderIndex.maximumSideFileBytes) + 1)
      try handle.close()
    case .regular:
      try decoy.write(to: url)
    }
  }

  static func mode(of url: URL) -> mode_t? {
    var info = stat()
    return lstat(url.path, &info) == 0 ? (info.st_mode & S_IFMT) : nil
  }

  /// True when the entry at `url` is still exactly what `plant` made.
  static func entryUnchanged(_ kind: EntryKind, at url: URL, scratch: Scratch) -> Bool {
    let manager = FileManager.default
    switch kind {
    case .link:
      return mode(of: url) == S_IFLNK
        && (try? manager.destinationOfSymbolicLink(atPath: url.path)) == scratch.sentinel.path
    case .dangling:
      return mode(of: url) == S_IFLNK
        && (try? manager.destinationOfSymbolicLink(atPath: url.path))
          == scratch.danglingTarget.path
        && !manager.fileExists(atPath: scratch.danglingTarget.path)
    case .fifo:
      return mode(of: url) == S_IFIFO
    case .directory:
      return mode(of: url) == S_IFDIR
        && (try? manager.contentsOfDirectory(atPath: url.path)) == ["inner.txt"]
    case .oversized:
      return mode(of: url) == S_IFREG
    case .regular:
      return mode(of: url) == S_IFREG && (try? Data(contentsOf: url)) == decoy
    }
  }

  static func leftoverTemporaries(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
      .filter { $0.hasSuffix(".tmp") }
  }

  // MARK: - Bounded runs

  final class Unsafe<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
  }

  /// Runs `body` on its own thread and returns its result, or nil when it did not finish within
  /// `seconds`. A blocked FIFO open is released by opening `fifo` from the other end (read-write
  /// counts as both) and holding it until the thread ends or a second bound passes. The waits
  /// suspend (`AsyncTestLatch`): the test holds no thread of the cooperative pool meanwhile.
  static func finishes<T: Sendable>(
    within seconds: Double = 5, releasing fifo: URL? = nil, _ body: @escaping @Sendable () -> T
  ) async -> T? {
    let box = Unsafe<T?>(nil)
    let done = AsyncTestLatch()
    Thread.detachNewThread {
      box.value = body()
      done.signal()
    }
    if await done.wait(seconds: seconds) { return box.value }
    var held: Int32 = -1
    if let fifo { held = open(fifo.path, O_RDWR | O_NONBLOCK) }
    _ = await done.wait(seconds: 5)
    if held >= 0 { _ = close(held) }
    return nil
  }

  static func threw(_ body: () throws -> Void) -> Bool {
    do {
      try body()
      return false
    } catch {
      return true
    }
  }

  /// 0 when the call succeeded (its descriptor is closed again), else the errno of the refusal.
  static func code(_ body: () throws -> Int32) -> Int32 {
    do {
      let descriptor = try body()
      _ = close(descriptor)
      return 0
    } catch let failure as SessionFileOpen.Failure {
      return failure.code
    } catch {
      return -1
    }
  }

  static func refused(_ code: Int32) -> Bool {
    code != 0 && SessionFileOpen.Failure(code: code).isNotRegularFile
  }

  // MARK: - A real session

  static let sessionID = SessionID(rawValue: "sidefile-session")
  static let base = Date(timeIntervalSince1970: 1_750_000_000)

  static func header() -> SessionHeader {
    SessionHeader(
      sessionID: sessionID, backend: .claudeCode, worktree: "/tmp/wt", createdAt: base)
  }

  static func event(_ kind: AgentEvent.Kind, seq: UInt64 = 0) -> AgentEvent {
    AgentEvent(
      sessionID: sessionID, seq: seq, at: base, backend: .claudeCode, nativeType: "test",
      kind: kind)
  }

  static func text(_ seq: UInt64) -> AgentEvent {
    event(
      .assistantText(TextChunk(messageID: "m\(seq)", text: "event \(seq)", isPartial: false)),
      seq: seq)
  }

  struct Session {
    let url: URL
    let header: SessionHeader
    let events: [AgentEvent]
  }

  /// Two turns written through the normal writer: events 1...6, both side files present.
  static func makeSession(in directory: URL) async throws -> Session {
    let url = directory.appendingPathComponent("transcript.jsonl")
    let header = header()
    let writer = try TranscriptWriter.appOwned(url: url, header: header)
    var events: [AgentEvent] = []
    for turn in 1...2 {
      events.append(
        try await writer.append(
          event(.userText(TextChunk(messageID: "u\(turn)", text: "q\(turn)", isPartial: false)))))
      events.append(
        try await writer.append(
          event(
            .assistantText(TextChunk(messageID: "a\(turn)", text: "a\(turn)", isPartial: false)))))
      events.append(
        try await writer.append(event(.runFinished(RunFinished(outcome: .completed)))))
    }
    try await writer.close()
    return Session(url: url, header: header, events: events)
  }

  // MARK: - SessionFileOpen: opens

  @Test(arguments: [SessionFileOpen.Access.read, .append, .write], TranscriptSideFileNoFollowTests.unitKinds)
  func openExistingRefusesEveryEntryButARegularFile(
    access: SessionFileOpen.Access, kind: EntryKind
  ) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let result = try #require(
      await Self.finishes(releasing: kind == .fifo ? name : nil) {
        Self.code { try SessionFileOpen.openExisting(path, access) }
      })
    if kind == .regular {
      #expect(result == 0)
    } else {
      #expect(Self.refused(result), "kind \(kind) was not refused (code \(result))")
    }
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  @Test(arguments: TranscriptSideFileNoFollowTests.unitKinds)
  func createExclusiveNeverCreatesThroughAnExistingEntry(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let result = try #require(
      await Self.finishes(releasing: kind == .fifo ? name : nil) {
        Self.code { try SessionFileOpen.createExclusive(path, mode: 0o666) }
      })
    #expect(result == EEXIST)
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  // MARK: - SessionFileOpen: reads

  // MARK: - SessionFileOpen: create, replace, remove

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory, .regular, .oversized])
  func writeNewFileReplacesTheEntryAndNeverWritesThroughIt(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let contents = Data("header line\n".utf8)
    // nil: the write failed (it did not hang).
    let attempt = try #require(
      await Self.finishes(releasing: kind == .fifo ? name : nil) { () -> SessionFileOpen.Identity? in
        try? SessionFileOpen.writeNewFile(path, contents: contents, mode: 0o666)
      })
    try scratch.expectSentinelUntouched()
    if kind == .directory {
      // A directory is never replaced: the write fails and the directory is left as it is.
      #expect(attempt == nil)
      #expect(Self.entryUnchanged(.directory, at: name, scratch: scratch))
    } else {
      let identity = try #require(attempt)
      #expect(Self.mode(of: name) == S_IFREG)
      #expect(try Data(contentsOf: name) == contents)
      #expect(try SessionFileOpen.inspectRegularFile(path).identity == identity)
    }
    #expect(Self.leftoverTemporaries(in: scratch.session).isEmpty)
  }

  // MARK: - Side files: reads

  // MARK: - Side files: the render-index appender

  @Test(arguments: [EntryKind.link, .dangling, .fifo])
  func appendersReplaceAnEntryPlantedBeforeTheyStartAndNeverWriteThroughIt(
    kind: EntryKind
  ) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let transcript = scratch.session.appendingPathComponent("transcript.jsonl")
    let indexName = TranscriptRenderIndex.url(for: transcript)
    let settledName = TranscriptRenderIndex.settledHistoryURL(for: transcript)
    try Self.plant(kind, at: indexName, scratch: scratch)
    try Self.plant(kind, at: settledName, scratch: scratch)
    let header = Self.header()

    // The exploit form: an appender on a session whose side-file names are links, then records
    // appended through the normal API.
    let finished = try #require(
      await Self.finishes(releasing: kind == .fifo ? indexName : nil) { () -> Bool in
        guard
          let appender = try? TranscriptRenderIndexAppender(
            newTranscriptAt: transcript, header: header, canonicalHeaderBytes: 120)
        else { return false }
        do {
          for seq in 1...3 { try appender.append(Self.text(UInt64(seq)), canonicalByteLength: 40) }
          try appender.sync()
          for seq in 4...5 { try appender.append(Self.text(UInt64(seq)), canonicalByteLength: 40) }
          try appender.close()
          return true
        } catch {
          return false
        }
      })
    #expect(finished)
    try scratch.expectSentinelUntouched()
    #expect(Self.mode(of: indexName) == S_IFREG)
    #expect(Self.mode(of: settledName) == S_IFREG)
    let lines = String(decoding: try Data(contentsOf: indexName), as: UTF8.self)
      .split(separator: "\n")
    #expect(lines.count == 1 + 5, "the header and five records")
    #expect(Self.leftoverTemporaries(in: scratch.session).isEmpty)
  }

  // MARK: - Side files: the settled-history appender

  // MARK: - Side files: reopening an existing session

  // MARK: - Side files: rebuild

  // MARK: - Side files: invalidate

  @Test(arguments: Side.allCases, [EntryKind.regular, .link, .dangling, .fifo, .directory])
  func invalidateUnlinksTheEntryItselfAndNeverRecurses(side: Side, kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let name = side.url(for: session.url)
    let other = (side == .index ? Side.settled : Side.index).url(for: session.url)
    try scratch.resetSentinel(try Data(contentsOf: name))
    try Self.plant(kind, at: name, scratch: scratch)
    let url = session.url

    let threw = try #require(
      await Self.finishes(releasing: kind == .fifo ? name : nil) {
        Self.threw {
          switch side {
          case .index: try TranscriptRenderIndex.invalidate(for: url)
          case .settled: try TranscriptRenderIndex.invalidateSettledHistory(for: url)
          }
        }
      })
    try scratch.expectSentinelUntouched()
    if kind == .directory {
      #expect(threw)
      #expect(Self.entryUnchanged(.directory, at: name, scratch: scratch))
    } else {
      #expect(!threw)
      #expect(Self.mode(of: name) == nil, "the \(kind) entry was not removed")
    }
    // `invalidate` removes both side files even when one of them could not be removed.
    if side == .index {
      #expect(Self.mode(of: other) == nil)
    } else {
      #expect(Self.mode(of: other) == S_IFREG)
    }
    // A missing entry is not an error.
    try TranscriptRenderIndex.invalidate(for: scratch.session.appendingPathComponent("none.jsonl"))
  }

  // MARK: - The transcript itself: hydrate, preview, the seed's seam

  // MARK: - The diagnostic report's reads of a transcript

  // MARK: - mapRegularFile: the map path and the read path
}
