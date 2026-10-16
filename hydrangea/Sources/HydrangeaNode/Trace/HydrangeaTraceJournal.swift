import Foundation
import HydrangeaProtocol

/// One session's crash-safe record of trace events not yet sealed
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.4):
///
///     <durabilityStoreRoot>/hydrangea/trace/<sessionID>/open-g<generation>.jsonl
///     <durabilityStoreRoot>/hydrangea/trace/<sessionID>/state.json
///
/// The `.jsonl` is append-only, one `ProtocolJSON` event per line, synced at most every
/// `syncIntervalMs` (and on every reset). `state.json` is the producer's chain position, written
/// atomically *before* each head advance, so a crash between the two is repaired on the next open:
/// the manifest is already stored, and the state names it.
///
/// A torn final line (a crash mid-append) is dropped on recovery, and the file truncated to the
/// last whole line. The journal holds plaintext argv and paths, at the trust level of the host's
/// own shell-event table; replicas only ever hold sealed segments.
final class HydrangeaTraceJournal {
    /// The producer's position in its session's chain.
    struct State: Codable, Equatable, Sendable {
        /// The owner generation this state was written under.
        var generation: UInt64
        /// Every event with `seq ≤ sealedThroughSeq` in this generation is sealed.
        var sealedThroughSeq: UInt64
        /// The chain's newest manifest: the next segment's parent.
        var manifestID: String?
        /// The newest manifest's `snapshotSeq` in this generation (0 before the first seal).
        var snapshotSeq: UInt64
        /// Sealed ciphertext bytes in the chain since its last rebase.
        var chainBytes: UInt64
        /// Manifests in the chain since its last rebase.
        var chainManifests: Int
        /// The chain was truncated: only never-dropped kinds are recorded from now on.
        var truncated: Bool
    }

    enum JournalError: Error, Equatable {
        /// A session ID that cannot name a directory (empty, a path separator, a dot entry).
        case invalidSessionID(String)
    }

    static func directory(durabilityStoreRoot: URL, sessionID: SessionID) throws -> URL {
        let raw = sessionID.rawValue
        guard !raw.isEmpty, !raw.contains("/"), !raw.contains("\\"), raw != ".", raw != ".."
        else { throw JournalError.invalidSessionID(raw) }
        return durabilityStoreRoot
            .appendingPathComponent("hydrangea/trace", isDirectory: true)
            .appendingPathComponent(raw, isDirectory: true)
    }

    let directory: URL
    let generation: UInt64
    let syncIntervalMs: UInt64
    private var handle: FileHandle?
    private var lastSyncMs: UInt64 = 0
    private(set) var dirty = false

    init(
        durabilityStoreRoot: URL, sessionID: SessionID, generation: UInt64,
        syncIntervalMs: UInt64 = 250
    ) throws {
        directory = try Self.directory(durabilityStoreRoot: durabilityStoreRoot, sessionID: sessionID)
        self.generation = generation
        self.syncIntervalMs = syncIntervalMs
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? handle?.close() }

    var fileURL: URL { directory.appendingPathComponent("open-g\(generation).jsonl") }
    var stateURL: URL { directory.appendingPathComponent("state.json") }

    // MARK: Events

    /// Every whole event in the journal, in order. A torn or undecodable tail is cut off.
    func recover() throws -> [HydrangeaTraceEvent] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return [] }
        var events: [HydrangeaTraceEvent] = []
        var goodLength = 0
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            guard let newline = data[lineStart...].firstIndex(of: 0x0A) else { break }
            let line = data[lineStart..<newline]
            guard let event = try? ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(line))
            else { break }
            events.append(event)
            lineStart = data.index(after: newline)
            goodLength = data.distance(from: data.startIndex, to: lineStart)
        }
        if goodLength < data.count {
            try rewrite(Data(data.prefix(goodLength)))
        }
        return events
    }

    /// Appends events; syncs if the last sync is older than the interval. Returns the bytes written.
    @discardableResult
    func append(_ events: [HydrangeaTraceEvent], nowMs: UInt64) throws -> Int {
        guard !events.isEmpty else { return 0 }
        var data = Data()
        for event in events {
            data.append(try event.encodedLine())
            data.append(0x0A)
        }
        let handle = try openHandle()
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        dirty = true
        syncIfDue(nowMs: nowMs)
        return data.count
    }

    func syncIfDue(nowMs: UInt64) {
        guard dirty, nowMs >= lastSyncMs + syncIntervalMs else { return }
        sync(nowMs: nowMs)
    }

    func sync(nowMs: UInt64) {
        guard dirty else { return }
        try? handle?.synchronize()
        dirty = false
        lastSyncMs = nowMs
    }

    /// Replaces the journal with `events` (empty after a seal), atomically.
    func reset(keeping events: [HydrangeaTraceEvent]) throws {
        var data = Data()
        for event in events {
            data.append(try event.encodedLine())
            data.append(0x0A)
        }
        try rewrite(data)
    }

    private func rewrite(_ data: Data) throws {
        try? handle?.close()
        handle = nil
        try data.write(to: fileURL, options: .atomic)
        dirty = false
    }

    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try Data().write(to: fileURL, options: .atomic)
        }
        let opened = try FileHandle(forWritingTo: fileURL)
        handle = opened
        return opened
    }

    func close(nowMs: UInt64) {
        sync(nowMs: nowMs)
        try? handle?.close()
        handle = nil
    }

    // MARK: State

    func readState() -> State? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? ProtocolJSON.decode(State.self, from: data)
    }

    func writeState(_ state: State) throws {
        try ProtocolJSON.encode(state).write(to: stateURL, options: .atomic)
    }
}
