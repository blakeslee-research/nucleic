import Foundation
import HydrangeaProtocol
import HydrangeadControl
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// What the daemon keeps of a session across a restart: who it is, where it works and the
/// provider's own session id, which is what a later turn resumes. Everything else a session holds
/// (its queue, its backend process, its leases) belongs to one daemon run and is rebuilt or dropped.
public struct HydrangeadStoredSession: Codable, Sendable, Equatable {
    public var sessionID: SessionID
    public var backend: BackendID
    public var worktree: String
    public var model: String?
    public var effort: String?
    /// The first words of the opening turn, for a session list.
    public var title: String?
    /// The provider's session id, from the first `sessionStarted`; nil until a turn reported one.
    public var nativeSessionID: String?
    public var startedAt: Date
    /// Set once the session was stopped. A session without it is resumable.
    public var finishedAt: Date?

    public init(
        sessionID: SessionID, backend: BackendID, worktree: String, model: String? = nil,
        effort: String? = nil, title: String? = nil, nativeSessionID: String? = nil,
        startedAt: Date, finishedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.worktree = worktree
        self.model = model
        self.effort = effort
        self.title = title
        self.nativeSessionID = nativeSessionID
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// The daemon's session table on disk, under the node's rooted persistence
/// (`HydrangeadConfiguration.sessionsDirectory`, a 0700 directory of 0600 files):
///
/// - `<id>.session.json`: the ``HydrangeadStoredSession``, replaced atomically whenever one of its
///   fields changes (a start, the provider's session id, a stop);
/// - `<id>.events.jsonl`: the session's **complete transcript**, its events under their daemon
///   cursors, one JSON object per line, appended as they arrive and never trimmed. It goes only when
///   the session is removed (``remove(_:)``: a start under a finished id, or the controller dropping
///   the oldest finished sessions past its cap).
///
/// Memory stays bounded however long a transcript grows. ``load()`` hands back only the newest
/// `backlog` events (the controller's in-memory ring) and keeps, per session, a sparse index of
/// (cursor, byte offset) every ``indexStride`` events; ``events(_:after:limit:)`` seeks to the
/// nearest index entry at or before the cursor and scans forward, so a read costs at most one stride
/// of lines plus the page, wherever it starts.
///
/// A crash can cut the last append short. On load a final record without its newline is dropped and
/// the file truncated back to the last whole line (named to ``onFailure``), so a later append never
/// glues onto it. A corrupt record in the middle is skipped and named; every other line stands.
/// Writing never throws: a store that cannot write reports once to ``onFailure`` per failing call
/// and the daemon runs on with in-memory sessions (a disk that is full must not stop an agent).
public final class HydrangeadSessionStore: @unchecked Sendable {
    /// A session as read back: its record, the newest `backlog` events (oldest first) and the
    /// cursor of the last event the transcript holds.
    public struct Loaded: Sendable {
        public let session: HydrangeadStoredSession
        public let events: [ControlSessionEvent]
        public let lastCursor: UInt64
    }

    /// Events between two entries of a transcript's offset index.
    static let indexStride = 64
    private static let chunkBytes = 256 * 1024

    /// What the store knows of one open transcript.
    private struct Transcript {
        /// (cursor, byte offset of its line), one per ``indexStride`` events, ascending.
        var index: [(cursor: UInt64, offset: UInt64)] = []
        var events = 0
        /// Bytes through the last whole line: where the next append goes.
        var size: UInt64 = 0
        var firstCursor: UInt64?
        var lastCursor: UInt64 = 0
    }

    public let directory: URL
    /// How many of a session's newest events ``load()`` returns (`sessions.eventBacklog`). The file
    /// itself keeps all of them.
    public let backlog: Int
    private let lock = NSLock()
    private var transcripts: [SessionID: Transcript] = [:]
    private let onFailure: @Sendable (String) -> Void

    public init(
        directory: URL, backlog: Int,
        onFailure: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("hydrangead: session store: \(message)\n".utf8))
        }
    ) {
        self.directory = directory
        self.backlog = max(1, backlog)
        self.onFailure = onFailure
    }

    // MARK: Paths

    /// A file name for a session id: every byte that is not a letter, digit, `-` or `_` is
    /// percent-encoded, so an id can never name a path.
    static func fileStem(_ id: SessionID) -> String {
        var stem = ""
        for byte in id.rawValue.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                stem.append(Character(UnicodeScalar(byte)))
            default:
                stem += String(format: "%%%02X", byte)
            }
        }
        return stem
    }

    func recordURL(_ id: SessionID) -> URL {
        directory.appendingPathComponent(Self.fileStem(id) + ".session.json")
    }

    func eventsURL(_ id: SessionID) -> URL {
        directory.appendingPathComponent(Self.fileStem(id) + ".events.jsonl")
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    // MARK: Writing

    /// Replace the session's record.
    public func save(_ session: HydrangeadStoredSession) {
        lock.withLock {
            do {
                try ensureDirectory()
                let url = recordURL(session.sessionID)
                try ProtocolJSON.encode(session).write(to: url, options: .atomic)
                chmod(url.path, 0o600)
            } catch {
                onFailure("cannot save session \(session.sessionID.rawValue): \(error)")
            }
        }
    }

    /// File one event at the end of the session's transcript.
    public func append(_ event: ControlSessionEvent, for id: SessionID) {
        lock.withLock {
            do {
                try ensureDirectory()
                let url = eventsURL(id)
                var line = try ProtocolJSON.encode(event)
                line.append(0x0A)
                if !FileManager.default.fileExists(atPath: url.path) {
                    guard FileManager.default.createFile(
                        atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                    else { throw CocoaError(.fileWriteUnknown) }
                    transcripts[id] = Transcript()
                } else if transcripts[id] == nil {
                    transcripts[id] = scan(id).transcript
                }
                var transcript = transcripts[id] ?? Transcript()
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                // Append where the last whole line ends, which is the file's end unless a record
                // was cut short, and then the cut goes.
                try handle.truncate(atOffset: transcript.size)
                try handle.seek(toOffset: transcript.size)
                try handle.write(contentsOf: line)
                if transcript.events % Self.indexStride == 0 {
                    transcript.index.append((event.cursor, transcript.size))
                }
                transcript.events += 1
                transcript.size += UInt64(line.count)
                transcript.firstCursor = transcript.firstCursor ?? event.cursor
                transcript.lastCursor = event.cursor
                transcripts[id] = transcript
            } catch {
                onFailure("cannot append to session \(id.rawValue)'s events: \(error)")
            }
        }
    }

    /// Forget a session: its record and its whole transcript.
    public func remove(_ id: SessionID) {
        lock.withLock {
            transcripts.removeValue(forKey: id)
            try? FileManager.default.removeItem(at: recordURL(id))
            try? FileManager.default.removeItem(at: eventsURL(id))
        }
    }

    // MARK: Reading

    /// Every stored session, oldest start first, with its newest `backlog` events. Files that do not
    /// decode are skipped (and named to ``onFailure``): one corrupt record must not keep the others
    /// from coming back. A transcript whose last record a crash cut short is repaired here.
    public func load() -> [Loaded] {
        lock.withLock {
            guard
                let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            else { return [] }
            var loaded: [Loaded] = []
            for name in names.sorted() where name.hasSuffix(".session.json") {
                let url = directory.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url),
                    let session = try? ProtocolJSON.decode(HydrangeadStoredSession.self, from: data)
                else {
                    onFailure("skipping unreadable session record \(name)")
                    continue
                }
                let id = session.sessionID
                let result = scan(id, keepTail: backlog, repair: true)
                transcripts[id] = result.transcript
                loaded.append(
                    Loaded(
                        session: session, events: result.tail, lastCursor: result.transcript.lastCursor)
                )
            }
            return loaded.sorted {
                ($0.session.startedAt, $0.session.sessionID.rawValue)
                    < ($1.session.startedAt, $1.session.sessionID.rawValue)
            }
        }
    }

    /// The cursor of the first event the transcript holds; nil when it holds none.
    public func firstCursor(_ id: SessionID) -> UInt64? {
        lock.withLock { transcripts[id]?.firstCursor }
    }

    /// Up to `limit` events of the session's transcript with a cursor past `after`, oldest first,
    /// read from disk. Empty when there are none (or the session has no transcript).
    public func events(_ id: SessionID, after: UInt64, limit: Int) -> [ControlSessionEvent] {
        lock.withLock {
            guard limit > 0, let transcript = transcripts[id], transcript.lastCursor > after else {
                return []
            }
            // The line holding cursor `after + 1` is at or after the last entry at or before it.
            let start = transcript.index.last { $0.cursor <= after + 1 }?.offset ?? 0
            var page: [ControlSessionEvent] = []
            walk(eventsURL(id), from: start, end: transcript.size) { line, _ in
                guard let event = try? ProtocolJSON.decode(ControlSessionEvent.self, from: line)
                else { return true }
                if event.cursor > after { page.append(event) }
                return page.count < limit
            }
            return page
        }
    }

    // MARK: Scanning

    /// Call `body(line, offset)` for each newline-terminated, non-empty line in `[from, end)` (or to
    /// the end of the file) until it returns false. A last line without its newline is not delivered.
    private func walk(_ url: URL, from: UInt64, end: UInt64?, _ body: (Data, UInt64) -> Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var position = from
        var carry = Data()
        var carryOffset = from
        while end.map({ position < $0 }) ?? true {
            guard (try? handle.seek(toOffset: position)) != nil else { return }
            let wanted = end.map { min(UInt64(Self.chunkBytes), $0 - position) }
                ?? UInt64(Self.chunkBytes)
            guard let chunk = try? handle.read(upToCount: Int(wanted)), !chunk.isEmpty else { return }
            position += UInt64(chunk.count)
            carry.append(chunk)
            var consumed = 0
            while let newline = carry[(carry.startIndex + consumed)...].firstIndex(of: 0x0A) {
                let line = carry[(carry.startIndex + consumed)..<newline]
                let offset = carryOffset + UInt64(consumed)
                consumed = newline - carry.startIndex + 1
                if !line.isEmpty, !body(Data(line), offset) { return }
            }
            carryOffset += UInt64(consumed)
            carry = Data(carry.dropFirst(consumed))
        }
    }

    /// Read the whole transcript once: its index, its extent, and (with `keepTail`) its newest
    /// events. With `repair`, a final record a crash cut short is dropped and the file truncated.
    private func scan(
        _ id: SessionID, keepTail: Int = 0, repair: Bool = false
    ) -> (transcript: Transcript, tail: [ControlSessionEvent]) {
        let url = eventsURL(id)
        var transcript = Transcript()
        var tail: [ControlSessionEvent] = []
        guard FileManager.default.fileExists(atPath: url.path) else { return (transcript, tail) }
        var skipped = 0
        var wholeLines: UInt64 = 0
        walk(url, from: 0, end: nil) { line, offset in
            wholeLines = offset + UInt64(line.count) + 1
            guard let event = try? ProtocolJSON.decode(ControlSessionEvent.self, from: line) else {
                skipped += 1
                return true
            }
            if transcript.events % Self.indexStride == 0 {
                transcript.index.append((event.cursor, offset))
            }
            transcript.events += 1
            transcript.firstCursor = transcript.firstCursor ?? event.cursor
            transcript.lastCursor = event.cursor
            if keepTail > 0 {
                tail.append(event)
                if tail.count > keepTail * 2 { tail.removeFirst(tail.count - keepTail) }
            }
            return true
        }
        if tail.count > keepTail { tail.removeFirst(tail.count - keepTail) }
        transcript.size = wholeLines
        if skipped > 0 {
            onFailure("session \(id.rawValue)'s events: skipped \(skipped) unreadable record(s)")
        }
        if repair {
            let onDisk =
                ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
                .uint64Value ?? wholeLines
            if onDisk > wholeLines {
                onFailure(
                    "session \(id.rawValue)'s events: dropped a \(onDisk - wholeLines)-byte partial last record"
                )
                if let handle = try? FileHandle(forWritingTo: url) {
                    try? handle.truncate(atOffset: wholeLines)
                    try? handle.close()
                }
            }
        }
        return (transcript, tail)
    }
}
