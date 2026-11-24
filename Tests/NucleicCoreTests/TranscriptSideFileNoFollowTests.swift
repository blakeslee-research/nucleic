import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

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
  static let sideFileKinds: [EntryKind] = [.link, .dangling, .fifo, .directory, .oversized]
  static let swapKinds: [EntryKind] = [.link, .dangling, .fifo, .directory, .regular]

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
  /// counts as both) and holding it until the thread ends or a second bound passes.
  static func finishes<T: Sendable>(
    within seconds: Double = 5, releasing fifo: URL? = nil, _ body: @escaping @Sendable () -> T
  ) -> T? {
    let box = Unsafe<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      box.value = body()
      done.signal()
    }
    if done.wait(timeout: .now() + seconds) == .success { return box.value }
    var held: Int32 = -1
    if let fifo { held = open(fifo.path, O_RDWR | O_NONBLOCK) }
    _ = done.wait(timeout: .now() + 5)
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
  ) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let result = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) {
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

  @Test func openExistingReportsAMissingEntry() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let path = scratch.session.appendingPathComponent("absent").path
    do {
      _ = try SessionFileOpen.openExisting(path, .read)
      Issue.record("a missing file opened")
    } catch let failure as SessionFileOpen.Failure {
      #expect(failure.isMissing)
    }
  }

  @Test(arguments: TranscriptSideFileNoFollowTests.unitKinds)
  func createExclusiveNeverCreatesThroughAnExistingEntry(kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let result = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) {
        Self.code { try SessionFileOpen.createExclusive(path) }
      })
    #expect(result == EEXIST)
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  @Test func createExclusiveCreatesANewEmptyRegularFile() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("fresh")
    let descriptor = try SessionFileOpen.createExclusive(name.path)
    defer { _ = close(descriptor) }
    #expect(Self.mode(of: name) == S_IFREG)
    #expect(try Data(contentsOf: name).isEmpty)
    #expect(SessionFileOpen.identity(ofDescriptor: descriptor) != nil)
  }

  // MARK: - SessionFileOpen: reads

  @Test(arguments: [true, false], TranscriptSideFileNoFollowTests.unitKinds)
  func boundedReadsRefuseEveryEntryButARegularFile(mapped: Bool, kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let result = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> Int32 in
        do {
          if mapped {
            _ = try SessionFileOpen.mapRegularFile(path, limit: 1 << 20)
          } else {
            _ = try SessionFileOpen.readRegularFile(path, limit: 1 << 20)
          }
          return 0
        } catch let failure as SessionFileOpen.Failure {
          return failure.code
        } catch {
          return -1
        }
      })
    if kind == .regular {
      #expect(result == 0)
    } else {
      #expect(Self.refused(result), "kind \(kind) was read (code \(result))")
    }
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  @Test(arguments: [true, false])
  func boundedReadsEnforceTheLimitExactly(mapped: Bool) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    func read(_ path: String, limit: Int) throws -> Data {
      if mapped { return try SessionFileOpen.mapRegularFile(path, limit: limit) }
      return try SessionFileOpen.readRegularFile(path, limit: limit)
    }
    let sixteen = scratch.session.appendingPathComponent("sixteen")
    let bytes = Data("0123456789abcdef".utf8)
    try bytes.write(to: sixteen)
    #expect(try read(sixteen.path, limit: 16) == bytes)
    #expect(try read(sixteen.path, limit: 17) == bytes)
    do {
      _ = try read(sixteen.path, limit: 15)
      Issue.record("a file over the limit was read")
    } catch let failure as SessionFileOpen.Failure {
      #expect(failure.isTooLarge)
    }
    let empty = scratch.session.appendingPathComponent("empty")
    try Data().write(to: empty)
    #expect(try read(empty.path, limit: 16).isEmpty)
    // A sparse file larger than the limit is refused by its fstat size, without being read.
    let sparse = scratch.session.appendingPathComponent("sparse")
    #expect(FileManager.default.createFile(atPath: sparse.path, contents: nil))
    let handle = try FileHandle(forWritingTo: sparse)
    try handle.truncate(atOffset: 1 << 21)
    try handle.close()
    do {
      _ = try read(sparse.path, limit: 1 << 20)
      Issue.record("a sparse file over the limit was read")
    } catch let failure as SessionFileOpen.Failure {
      #expect(failure.isTooLarge)
    }
  }

  // MARK: - SessionFileOpen: create, replace, remove

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory, .regular, .oversized])
  func writeNewFileReplacesTheEntryAndNeverWritesThroughIt(kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    let contents = Data("header line\n".utf8)
    // nil: the write failed (it did not hang).
    let attempt = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> SessionFileOpen.Identity? in
        try? SessionFileOpen.writeNewFile(path, contents: contents)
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

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory, .regular])
  func removeEntryUnlinksOnlyTheEntry(kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    if kind == .directory {
      #expect(throws: SessionFileOpen.Failure.self) { try SessionFileOpen.removeEntry(name.path) }
      #expect(Self.entryUnchanged(.directory, at: name, scratch: scratch))
    } else {
      try SessionFileOpen.removeEntry(name.path)
      #expect(Self.mode(of: name) == nil)
    }
    try scratch.expectSentinelUntouched()
    // A missing entry is not an error.
    try SessionFileOpen.removeEntry(scratch.session.appendingPathComponent("absent").path)
  }

  @Test func identityComesFromTheDescriptorAndChangesWithTheFile() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Data("one".utf8).write(to: name)
    let descriptor = try SessionFileOpen.openExisting(name.path, .read)
    defer { _ = close(descriptor) }
    let first = try #require(SessionFileOpen.identity(ofDescriptor: descriptor))
    #expect(try SessionFileOpen.inspectRegularFile(name.path).identity == first)
    // The old file stays allocated (held open), so the replacement cannot reuse its inode.
    try FileManager.default.moveItem(at: name, to: scratch.session.appendingPathComponent("old"))
    try Data("two".utf8).write(to: name)
    #expect(try SessionFileOpen.inspectRegularFile(name.path).identity != first)
  }

  // MARK: - Side files: reads

  @Test(arguments: Side.allCases, TranscriptSideFileNoFollowTests.sideFileKinds)
  func readsNeverGoThroughAnEntryAtTheSideFileName(side: Side, kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let name = side.url(for: session.url)
    // The sentinel holds a VALID copy of the side file: a read through the link would succeed.
    try scratch.resetSentinel(try Data(contentsOf: name))
    try Self.plant(kind, at: name, scratch: scratch)
    let url = session.url
    let events = session.events
    let lastSequence = UInt64(events.count)

    let allRefused = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> Bool in
        let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
        switch side {
        case .index:
          return Self.threw { _ = try reader.validate() }
            && Self.threw { _ = try reader.readReverseBatch() }
            && Self.threw { _ = try reader.readForwardBatch(startingAtByteOffset: 0) }
        case .settled:
          guard let validation = try? reader.validate(expectedLastSequence: lastSequence) else {
            return false
          }
          if case .used = reader.loadSettledSeed(coveredBy: events).outcome { return false }
          return Self.threw { _ = try reader.readSettledHistory(validation: validation) }
        }
      })
    #expect(allRefused, "a read of \(side) at a \(kind) entry succeeded")
    try scratch.expectSentinelUntouched()
    // The read path never removes or replaces the entry.
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  @Test func theCursorSeekDoesNotReadTheIndexThroughALink() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let name = TranscriptRenderIndex.url(for: session.url)
    #expect(
      TranscriptFetchSeek.seek(transcriptURL: session.url, afterSeq: 2) != nil,
      "the regular index serves the seek")
    try scratch.resetSentinel(try Data(contentsOf: name))
    try Self.plant(.link, at: name, scratch: scratch)
    #expect(TranscriptFetchSeek.seek(transcriptURL: session.url, afterSeq: 2) == nil)
    try scratch.expectSentinelUntouched()
    try Self.plant(.fifo, at: name, scratch: scratch)
    let url = session.url
    let seek = try #require(
      Self.finishes(releasing: name) {
        TranscriptFetchSeek.seek(transcriptURL: url, afterSeq: 2) == nil
      })
    #expect(seek)
  }

  // MARK: - Side files: the render-index appender

  @Test(arguments: [EntryKind.link, .dangling, .fifo])
  func appendersReplaceAnEntryPlantedBeforeTheyStartAndNeverWriteThroughIt(
    kind: EntryKind
  ) throws {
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
      Self.finishes(releasing: kind == .fifo ? indexName : nil) { () -> Bool in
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

  @Test func theAppenderDoesNotStartOverADirectoryAtTheIndexName() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let transcript = scratch.session.appendingPathComponent("transcript.jsonl")
    let indexName = TranscriptRenderIndex.url(for: transcript)
    try Self.plant(.directory, at: indexName, scratch: scratch)
    #expect(throws: (any Error).self) {
      _ = try TranscriptRenderIndexAppender(
        newTranscriptAt: transcript, header: Self.header(), canonicalHeaderBytes: 120)
    }
    #expect(Self.entryUnchanged(.directory, at: indexName, scratch: scratch))
    #expect(Self.leftoverTemporaries(in: scratch.session).isEmpty)
    // The writer's own failure path (`invalidate`) leaves the directory and reports it.
    #expect(throws: (any Error).self) { try TranscriptRenderIndex.invalidate(for: transcript) }
    #expect(Self.entryUnchanged(.directory, at: indexName, scratch: scratch))
  }

  @Test(arguments: TranscriptSideFileNoFollowTests.swapKinds)
  func theIndexAppenderRefusesAnEntrySwappedInAfterTheFirstAppend(kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let transcript = scratch.session.appendingPathComponent("transcript.jsonl")
    let indexName = TranscriptRenderIndex.url(for: transcript)
    let appender = try TranscriptRenderIndexAppender(
      newTranscriptAt: transcript, header: Self.header(), canonicalHeaderBytes: 120)
    try appender.append(Self.text(1), canonicalByteLength: 40)
    // `sync` releases the descriptor: the next append reopens the name.
    try appender.sync()
    try Self.plant(kind, at: indexName, scratch: scratch, preserve: true)
    let box = Unsafe(appender)

    let refused = try #require(
      Self.finishes(releasing: kind == .fifo ? indexName : nil) {
        Self.threw { try box.value.append(Self.text(2), canonicalByteLength: 40) }
      })
    #expect(refused, "an append went through a \(kind) entry")
    try scratch.expectSentinelUntouched()
    // Nothing was written through it, and the append path did not remove or replace it.
    #expect(Self.entryUnchanged(kind, at: indexName, scratch: scratch))
    try? box.value.close()
  }

  @Test func aReleasedDescriptorIsReopenedAndStillAppendsToTheSameFile() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let transcript = scratch.session.appendingPathComponent("transcript.jsonl")
    let indexName = TranscriptRenderIndex.url(for: transcript)
    let appender = try TranscriptRenderIndexAppender(
      newTranscriptAt: transcript, header: Self.header(), canonicalHeaderBytes: 120)
    try appender.append(Self.text(1), canonicalByteLength: 40)
    try appender.sync()
    try appender.append(Self.text(2), canonicalByteLength: 40)
    try appender.sync()
    try appender.close()
    let lines = String(decoding: try Data(contentsOf: indexName), as: UTF8.self)
      .split(separator: "\n")
    #expect(lines.count == 3)
  }

  // MARK: - Side files: the settled-history appender

  @Test(arguments: TranscriptSideFileNoFollowTests.swapKinds)
  func theSettledAppenderRefusesAnEntrySwappedInAfterTheFirstChunk(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: session.url)
    let validation = try reader.validate(expectedLastSequence: 6)
    let records = try reader.readReverseBatch(maximumRecords: 20).records
    try #require(records.count == 6)
    let settledName = TranscriptRenderIndex.settledHistoryURL(for: session.url)
    let appender = try TranscriptSettledHistoryAppender(
      newHistoryAt: settledName, transcriptHeader: session.header,
      canonicalHeaderBytes: Int(validation.header.canonicalHeaderByteLength))
    for index in 0..<3 {
      try appender.consume(
        event: session.events[index], record: records[index],
        renderIndexByteEndOffset: 100 * (index + 1))
    }
    try appender.sync()
    try Self.plant(kind, at: settledName, scratch: scratch, preserve: true)
    let context = Unsafe((appender, session.events, records))

    let threw = try #require(
      Self.finishes(releasing: kind == .fifo ? settledName : nil) {
        let (appender, events, records) = context.value
        return Self.threw {
          for index in 3..<6 {
            try appender.consume(
              event: events[index], record: records[index],
              renderIndexByteEndOffset: 100 * (index + 1))
          }
        }
      })
    if kind == .regular {
      // A different regular file at the name: the pin refuses, the appender detaches quietly.
      #expect(!threw)
      #expect(appender.detached)
    } else {
      #expect(threw, "a chunk went through a \(kind) entry")
      #expect(!appender.detached)
    }
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: settledName, scratch: scratch))
    try? appender.close()
  }

  @Test(arguments: [EntryKind.link, .dangling, .fifo])
  func theSettledAppenderReplacesAnEntryPlantedBeforeItStarts(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let settledName = TranscriptRenderIndex.settledHistoryURL(for: session.url)
    try Self.plant(kind, at: settledName, scratch: scratch)
    let header = session.header
    let created = try #require(
      Self.finishes(releasing: kind == .fifo ? settledName : nil) { () -> Bool in
        (try? TranscriptSettledHistoryAppender(
          newHistoryAt: settledName, transcriptHeader: header, canonicalHeaderBytes: 100)) != nil
      })
    #expect(created)
    try scratch.expectSentinelUntouched()
    #expect(Self.mode(of: settledName) == S_IFREG)
  }

  // MARK: - Side files: reopening an existing session

  @Test func reopeningAppendersRefuseALinkAtTheName() async throws {
    // The index.
    do {
      let scratch = try Scratch()
      defer { scratch.remove() }
      let session = try await Self.makeSession(in: scratch.session)
      let name = TranscriptRenderIndex.url(for: session.url)
      try scratch.resetSentinel(try Data(contentsOf: name))
      try Self.plant(.link, at: name, scratch: scratch)
      #expect(
        TranscriptRenderIndexAppender(appendingTo: session.url, expectedLastSequence: 6) == nil)
      try scratch.expectSentinelUntouched()
      // The unusable index is invalidated, as before: the link ENTRY goes, never its target.
      #expect(Self.mode(of: name) == nil)
    }
    // The settled history.
    do {
      let scratch = try Scratch()
      defer { scratch.remove() }
      let session = try await Self.makeSession(in: scratch.session)
      let name = TranscriptRenderIndex.settledHistoryURL(for: session.url)
      try scratch.resetSentinel(try Data(contentsOf: name))
      let validation = try TranscriptRenderIndex.Reader(transcriptURL: session.url)
        .validate(expectedLastSequence: 6)
      try Self.plant(.link, at: name, scratch: scratch)
      #expect(
        TranscriptSettledHistoryAppender(
          appendingTo: session.url, validation: validation, initialHistory: nil) == nil)
      try scratch.expectSentinelUntouched()
      #expect(Self.entryUnchanged(.link, at: name, scratch: scratch))
    }
  }

  @Test func reopeningAnIntactSessionStillAppends() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let name = TranscriptRenderIndex.url(for: session.url)
    let appender = try #require(
      TranscriptRenderIndexAppender(appendingTo: session.url, expectedLastSequence: 6))
    try appender.append(Self.text(7), canonicalByteLength: 40)
    try appender.sync()
    try appender.append(Self.text(8), canonicalByteLength: 40)
    try appender.close()
    let lines = String(decoding: try Data(contentsOf: name), as: UTF8.self).split(separator: "\n")
    #expect(lines.count == 1 + 6 + 2)
  }

  @Test func theWriterEndToEndIsUnchangedForRegularFiles() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let url = scratch.session.appendingPathComponent("transcript.jsonl")
    let writer = try TranscriptWriter.appOwned(url: url, header: Self.header())
    for turn in 1...3 {
      _ = try await writer.append(
        Self.event(.userText(TextChunk(messageID: "u\(turn)", text: "q", isPartial: false))))
      _ = try await writer.append(
        Self.event(.assistantText(TextChunk(messageID: "a\(turn)", text: "a", isPartial: false))))
      _ = try await writer.append(Self.event(.runFinished(RunFinished(outcome: .completed))))
      try await writer.sync()
    }
    try await writer.close()
    let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
    let validation = try reader.validate(expectedLastSequence: 9)
    #expect(validation.lastSequence == 9)
    #expect(try reader.readSettledHistory(validation: validation)?.watermarkSequence == 9)
    #expect(try reader.readReverseBatch(maximumRecords: 20).records.count == 9)
  }

  // MARK: - Side files: rebuild

  @Test(arguments: Side.allCases, TranscriptSideFileNoFollowTests.sideFileKinds)
  func rebuildReplacesTheEntryByRenameAndNeverThroughIt(side: Side, kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let name = side.url(for: session.url)
    try scratch.resetSentinel(try Data(contentsOf: name))
    try Self.plant(kind, at: name, scratch: scratch)
    let url = session.url
    let events = session.events

    let succeeded = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> Bool in
        do {
          switch side {
          case .index:
            try TranscriptRenderIndex.rebuild(transcriptURL: url, events: events)
          case .settled:
            try TranscriptRenderIndex.rebuildSettledHistory(transcriptURL: url, events: events)
          }
          return true
        } catch {
          return false
        }
      })
    try scratch.expectSentinelUntouched()
    if kind == .directory {
      // Never a recursive removal: the directory stays, and the rebuild reports failure.
      #expect(!succeeded)
      #expect(Self.entryUnchanged(.directory, at: name, scratch: scratch))
    } else {
      #expect(succeeded, "the rebuild did not repair a \(kind) entry")
      #expect(Self.mode(of: name) == S_IFREG)
      let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
      let validation = try reader.validate(expectedLastSequence: 6)
      if side == .settled {
        #expect(try reader.readSettledHistory(validation: validation) != nil)
      }
    }
    #expect(Self.leftoverTemporaries(in: scratch.session).isEmpty)
  }

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory])
  func rebuildDoesNotReadTheTranscriptThroughAnEntry(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    // The sentinel is a VALID copy of the transcript: a read through the link would succeed.
    try scratch.resetSentinel(try Data(contentsOf: session.url))
    try Self.plant(kind, at: session.url, scratch: scratch)
    let url = session.url
    let events = session.events
    let threw = try #require(
      Self.finishes(releasing: kind == .fifo ? url : nil) {
        Self.threw { try TranscriptRenderIndex.rebuild(transcriptURL: url, events: events) }
      })
    #expect(threw)
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: url, scratch: scratch))
    #expect(Self.leftoverTemporaries(in: scratch.session).isEmpty)
  }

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
      Self.finishes(releasing: kind == .fifo ? name : nil) {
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

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory])
  func hydrateAndPreviewNeverReadTheTranscriptThroughAnEntry(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let reader = TranscriptRenderIndex.Reader(transcriptURL: session.url)
    let validation = try reader.validate(expectedLastSequence: UInt64(session.events.count))
    let records = try reader.readReverseBatch().records
    let record = try #require(records.last)
    // The regular transcript serves both reads.
    #expect(try reader.hydrate(record).seq == record.sequence)
    #expect(try reader.previewEvents(for: records, validation: validation).count == records.count)

    // The sentinel is a VALID copy of the transcript: a read through the link would succeed.
    try scratch.resetSentinel(try Data(contentsOf: session.url))
    try Self.plant(kind, at: session.url, scratch: scratch)
    let url = session.url
    let refused = try #require(
      Self.finishes(releasing: kind == .fifo ? url : nil) { () -> Bool in
        let reader = TranscriptRenderIndex.Reader(transcriptURL: url)
        return Self.threw { _ = try reader.hydrate(record) }
          && Self.threw { _ = try reader.previewEvents(for: records, validation: validation) }
      })
    #expect(refused, "a read of the transcript at a \(kind) entry succeeded")
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: url, scratch: scratch))
  }

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory])
  func theSeedOfARunningChatDoesNotReadTheTranscriptThroughAnEntry(kind: EntryKind) async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let session = try await Self.makeSession(in: scratch.session)
    let events = session.events
    let regular = TranscriptRenderIndex.Reader(transcriptURL: session.url)
      .loadSettledSeed(coveredBy: events)
    guard case .used = regular.outcome else {
      Issue.record("the regular transcript did not serve the seed: \(regular.outcome)")
      return
    }

    try scratch.resetSentinel(try Data(contentsOf: session.url))
    try Self.plant(kind, at: session.url, scratch: scratch)
    let url = session.url
    let usedAnyway = try #require(
      Self.finishes(releasing: kind == .fifo ? url : nil) { () -> Bool in
        let load = TranscriptRenderIndex.Reader(transcriptURL: url).loadSettledSeed(coveredBy: events)
        if case .used = load.outcome { return true }
        return false
      })
    #expect(!usedAnyway, "a seed was installed from a transcript that is a \(kind) entry")
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: url, scratch: scratch))
  }

  // MARK: - The diagnostic report's reads of a transcript

  @Test(arguments: [EntryKind.link, .dangling, .fifo, .directory, .oversized])
  func theDiagnosticReportDoesNotReadATranscriptThroughAnEntry(kind: EntryKind) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("transcript.jsonl")
    let contents = Data("{\"header\":true}\n{\"seq\":1}\n".utf8)
    try contents.write(to: name)
    let artifact = try SessionDiagnosticReport.TextArtifact.read(from: name)
    #expect(artifact.byteCount == contents.count)
    #expect(artifact.contents == String(decoding: contents, as: UTF8.self))

    // The sentinel is a valid transcript too: a read through the link would succeed.
    try scratch.resetSentinel(contents)
    try Self.plant(kind, at: name, scratch: scratch)
    let result = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> String in
        do {
          _ = try SessionDiagnosticReport.TextArtifact.read(from: name)
          return "read"
        } catch let error as CocoaError {
          return "cocoa \(error.code.rawValue)"
        } catch {
          return "other \(type(of: error))"
        }
      })
    // A refusal is an ordinary `CocoaError`, which the report records as an issue for that file.
    #expect(result.hasPrefix("cocoa "), "the report did not refuse a \(kind) entry: \(result)")
    if kind == .oversized {
      #expect(result == "cocoa \(CocoaError.fileReadTooLarge.rawValue)")
    }
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }

  @Test func theDiagnosticReportReportsAMissingTranscriptAsMissing() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("transcript.jsonl")
    do {
      _ = try SessionDiagnosticReport.TextArtifact.read(from: name)
      Issue.record("a missing transcript was read")
    } catch let error as CocoaError {
      #expect(error.code == .fileReadNoSuchFile)
    }
  }

  // MARK: - mapRegularFile: the map path and the read path

  /// Bytes that differ from chunk to chunk, so a misplaced positioned read shows up.
  static func patterned(count: Int) -> Data {
    Data(
      (0..<count).map { (index: Int) -> UInt8 in
        UInt8(truncatingIfNeeded: (index &* 31) &+ (index >> 8))
      })
  }

  @Test func theReadPathReturnsTheSameBytesAsTheMapPath() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    // More than two read chunks, not a multiple of the chunk size.
    let contents = Self.patterned(count: 700 * 1024 + 123)
    let name = scratch.session.appendingPathComponent("ordinary")
    try contents.write(to: name)
    let path = name.path
    let limit = 1 << 20
    let mapped = try SessionFileOpen.mapRegularFile(path, limit: limit, strategy: .map)
    let read = try SessionFileOpen.mapRegularFile(path, limit: limit, strategy: .read)
    let automatic = try SessionFileOpen.mapRegularFile(path, limit: limit)
    #expect(mapped == contents)
    #expect(read == contents)
    #expect(read == mapped)
    #expect(automatic == contents)
    // A file exactly at the limit, and an empty one, on the read path.
    #expect(
      try SessionFileOpen.mapRegularFile(path, limit: contents.count, strategy: .read) == contents)
    let empty = scratch.session.appendingPathComponent("empty")
    try Data().write(to: empty)
    #expect(try SessionFileOpen.mapRegularFile(empty.path, limit: 16, strategy: .read).isEmpty)
    // The result of the read path is indexed from zero, like a mapping, for callers that
    // index into it.
    #expect(read.startIndex == 0)
    #expect(read.firstIndex(of: contents[0]) == 0)
  }

  @Test(arguments: [SessionFileOpen.MapStrategy.map, .read])
  func theLimitIsEnforcedOnBothPathsForAFileLargerThanTheLimit(
    strategy: SessionFileOpen.MapStrategy
  ) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let contents = Self.patterned(count: 300 * 1024)
    let name = scratch.session.appendingPathComponent("large")
    try contents.write(to: name)
    let path = name.path
    for limit in [0, 1, 100 * 1024, contents.count - 1] {
      do {
        _ = try SessionFileOpen.mapRegularFile(path, limit: limit, strategy: strategy)
        Issue.record("a file over a limit of \(limit) was returned (\(strategy))")
      } catch let failure as SessionFileOpen.Failure {
        #expect(failure.isTooLarge, "limit \(limit): \(failure)")
      }
    }
    #expect(
      try SessionFileOpen.mapRegularFile(path, limit: contents.count, strategy: strategy)
        == contents)
    // A sparse file larger than the limit is refused by its `fstat` size, whichever path.
    let sparse = scratch.session.appendingPathComponent("sparse")
    #expect(FileManager.default.createFile(atPath: sparse.path, contents: nil))
    let handle = try FileHandle(forWritingTo: sparse)
    try handle.truncate(atOffset: 1 << 21)
    try handle.close()
    do {
      _ = try SessionFileOpen.mapRegularFile(sparse.path, limit: 1 << 20, strategy: strategy)
      Issue.record("a sparse file over the limit was returned (\(strategy))")
    } catch let failure as SessionFileOpen.Failure {
      #expect(failure.isTooLarge)
    }
  }

  @Test(arguments: [SessionFileOpen.MapStrategy.map, .read], TranscriptSideFileNoFollowTests.unitKinds)
  func bothPathsRefuseALinkAFIFOAndADirectoryAtTheName(
    strategy: SessionFileOpen.MapStrategy, kind: EntryKind
  ) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let name = scratch.session.appendingPathComponent("entry")
    try Self.plant(kind, at: name, scratch: scratch)
    let path = name.path
    // Bounded: a FIFO must not hang the test (the open is non-blocking; the bound releases it
    // should that ever regress).
    let result = try #require(
      Self.finishes(releasing: kind == .fifo ? name : nil) { () -> Int32 in
        do {
          _ = try SessionFileOpen.mapRegularFile(path, limit: 1 << 20, strategy: strategy)
          return 0
        } catch let failure as SessionFileOpen.Failure {
          return failure.code
        } catch {
          return -1
        }
      })
    if kind == .regular {
      #expect(result == 0)
    } else {
      #expect(Self.refused(result), "kind \(kind) was returned on \(strategy) (code \(result))")
    }
    try scratch.expectSentinelUntouched()
    #expect(Self.entryUnchanged(kind, at: name, scratch: scratch))
  }
}
