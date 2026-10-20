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
/// - `<id>.events.jsonl`: the session's events under their daemon cursors, one JSON object per line,
///   appended as they arrive. The file is trimmed to the latest `backlog` events when it has grown
///   past twice that and whenever the store is read, so what comes back is what
///   `sessions.eventBacklog` would have kept in memory.
///
/// A line a crash cut short is skipped on read; every other line stands. Writing never throws: a
/// store that cannot write reports once to ``onFailure`` per failing call and the daemon runs on
/// with in-memory sessions (a disk that is full must not stop an agent).
public final class HydrangeadSessionStore: @unchecked Sendable {
    /// A session as read back: its record and the events that survived the trim, oldest first.
    public struct Loaded: Sendable {
        public let session: HydrangeadStoredSession
        public let events: [ControlSessionEvent]
    }

    public let directory: URL
    /// How many events per session the store keeps.
    public let backlog: Int
    private let lock = NSLock()
    /// Lines each open events file holds, so a long-running session is trimmed without a re-read.
    private var lineCounts: [SessionID: Int] = [:]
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

    /// File one event at the end of the session's log.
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
                    lineCounts[id] = 0
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                let count = (lineCounts[id] ?? countLines(url)) + 1
                lineCounts[id] = count
                if count > backlog * 2 { try trim(id) }
            } catch {
                onFailure("cannot append to session \(id.rawValue)'s events: \(error)")
            }
        }
    }

    /// Forget a session: its record and its events.
    public func remove(_ id: SessionID) {
        lock.withLock {
            lineCounts.removeValue(forKey: id)
            try? FileManager.default.removeItem(at: recordURL(id))
            try? FileManager.default.removeItem(at: eventsURL(id))
        }
    }

    // MARK: Reading

    /// Every stored session, oldest start first, with its events trimmed to the backlog. Files that
    /// do not decode are skipped (and named to ``onFailure``): one corrupt record must not keep the
    /// others from coming back.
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
                let events = readEvents(session.sessionID)
                if lineCounts[session.sessionID] == nil { lineCounts[session.sessionID] = events.count }
                loaded.append(Loaded(session: session, events: events))
            }
            return loaded.sorted {
                ($0.session.startedAt, $0.session.sessionID.rawValue)
                    < ($1.session.startedAt, $1.session.sessionID.rawValue)
            }
        }
    }

    /// The session's events, trimmed to the backlog on disk as well when the file held more.
    private func readEvents(_ id: SessionID) -> [ControlSessionEvent] {
        let url = eventsURL(id)
        guard let data = try? Data(contentsOf: url) else { return [] }
        var events: [ControlSessionEvent] = []
        var lines = 0
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            lines += 1
            if let event = try? ProtocolJSON.decode(ControlSessionEvent.self, from: Data(line)) {
                events.append(event)
            }
        }
        if events.count > backlog { events.removeFirst(events.count - backlog) }
        if lines != events.count { rewrite(id, events) }
        return events
    }

    // MARK: Trimming

    private func countLines(_ url: URL) -> Int {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).count
    }

    /// Read the file back, which trims it (and rewrites it) when it holds more than the backlog.
    private func trim(_ id: SessionID) throws {
        _ = readEvents(id)
    }

    /// Replace the events file with exactly `events`.
    private func rewrite(_ id: SessionID, _ events: [ControlSessionEvent]) {
        do {
            var bytes = Data()
            for event in events {
                bytes.append(try ProtocolJSON.encode(event))
                bytes.append(0x0A)
            }
            let url = eventsURL(id)
            try bytes.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
            lineCounts[id] = events.count
        } catch {
            onFailure("cannot trim session \(id.rawValue)'s events: \(error)")
        }
    }
}
