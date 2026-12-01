import Foundation
import HydrangeaProtocol
#if canImport(os)
import os
#endif

/// The DB-aware session-storage integrity scan (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` §2
/// and D3): seven archived chats lost their canonical transcript while the DB still counted their
/// events, and nothing noticed. Once per launch, before the first compress/slim/prune sweep,
/// every chat the DB says has events must have `transcript.jsonl` in its directory or listed in
/// its archive. A chat that does not is quarantined: recorded in `sessions/.quarantine/<id>.json`
/// and left alone by every automatic storage pass (compression, slimming, runtime pruning, the
/// consuming unpack, retention deletion). An explicit user delete still removes the chat; the
/// record stays behind as evidence.
extension AppStore {
    #if canImport(os)
    nonisolated private static let integrityLog = Logger(subsystem: "com.nucleic", category: "session-storage")
    #endif

    nonisolated static func noteSessionStorageIntegrity(_ line: String) {
        #if canImport(os)
        integrityLog.notice("\(line, privacy: .public)")
        #else
        NSLog("%@", line)
        #endif
    }

    /// Run the scan once (shared by every caller: deferred startup maintenance and each storage
    /// sweep await the same task). Until it has finished, `eligibleSessionStorageDirectory`
    /// refuses every session, so no sweep runs unguarded. A scan that cannot load the session
    /// list leaves the flag unset (the next sweep retries) and logs that once.
    func scanSessionStorageIntegrity() async {
        guard !integrityScanFinished else { return }
        if let running = integrityScanTask {
            await running.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSessionStorageIntegrityScan()
        }
        integrityScanTask = task
        await task.value
        if integrityScanTask == task { integrityScanTask = nil }
    }

    private func performSessionStorageIntegrityScan() async {
        let sessions: [Session]
        do {
            sessions = try await database.loadAllSessions()
        } catch {
            if SessionStorageIntegrityScanner.claimFailureLog() {
                Self.noteSessionStorageIntegrity(
                    "Session storage integrity scan could not load sessions (\(error)); "
                        + "storage maintenance stays paused until it can")
            }
            return
        }
        let transferring = Set((try? await database.allActiveTransfers())?.map(\.sessionID) ?? [])
        let writable = !dataRootVerdict.isReadOnly
        let candidates = SessionStorageIntegrityScanner.candidates(
            from: sessions, ephemeralProjectID: Self.ephemeralProjectID)
        // The launch reconcile compares and retires only what nothing is reading; a session with
        // a reader (or mid-transfer, or moved away) gets its leftovers settled and nothing more.
        var scopes: [String: SessionStorageArchiver.ReconcileScope] = [:]
        var roots = Set<URL>()
        for session in sessions {
            let dir = URL(fileURLWithPath: session.transcriptPath).deletingLastPathComponent()
            guard dir.lastPathComponent == session.id.rawValue else { continue }
            roots.insert(dir.deletingLastPathComponent())
            let idle = session.movedToDeviceID == nil
                && eligibleSessionStorageDirectory(
                    for: session, transferring: transferring, allowingArchive: true,
                    forIntegrityScan: true) != nil
            scopes[session.id.rawValue] = idle ? .full : .leftovers
        }
        let knownIDs = Set(sessions.map(\.id.rawValue))
        let scanTime = now()
        let result = await Task.detached(priority: .utility) {
            SessionStorageIntegrityScanner.run(
                roots: roots, candidates: candidates, knownIDs: knownIDs, scopes: scopes,
                writable: writable, now: scanTime)
        }.value

        storageQuarantinedSessions = Set(result.quarantined.map(SessionID.init(rawValue:)))
        for record in result.newFindings {
            Self.noteSessionStorageIntegrity(
                "Session storage: quarantined \(record.sessionID) — \(record.reason)"
                    + (record.lastSeq.map { " (DB last_seq \($0))" } ?? "")
                    + "; automatic maintenance will leave its storage alone")
        }
        if !result.orphans.isEmpty {
            Self.noteSessionStorageIntegrity(
                "Session storage: \(result.orphans.count) entr\(result.orphans.count == 1 ? "y has" : "ies have") "
                    + "no session row (reported only): "
                    + result.orphans.sorted().prefix(20).joined(separator: ", "))
        }
        Self.noteSessionStorageIntegrity(
            "Session storage integrity scan: \(candidates.count) chats checked, "
                + "\(result.quarantined.count) quarantined (\(result.newFindings.count) new), "
                + "\(result.rootMissing.count) under a missing root, "
                + "\(result.listingsComputed) archive listings read, \(result.cacheHits) cached, "
                + "\(result.reconciled) reconciled")
        integrityScanFinished = true
    }
}

/// One `sessions/.quarantine/<id>.json`. Field names are the on-disk keys.
public struct SessionStorageQuarantineRecord: Codable, Sendable, Equatable {
    public var sessionID: String
    /// `missingTranscript`, `noStorage`, or `reconcile:<rule>`.
    public var reason: String
    public var detail: String?
    public var lastSeq: UInt64?
    public var transcriptPath: String?
    public var archiveSHA256: String?
    /// The archive's (or directory's) member names when the record was written.
    public var members: [String]?
    /// Where reconcile moved the copies it could not prove redundant.
    public var quarantinedPaths: [String]?
    public var detectedAt: Date

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case reason, detail
        case lastSeq = "last_seq"
        case transcriptPath = "transcript_path"
        case archiveSHA256 = "archive_sha256"
        case members
        case quarantinedPaths = "quarantined_paths"
        case detectedAt = "detected_at"
    }

    public init(
        sessionID: String, reason: String, detail: String? = nil, lastSeq: UInt64? = nil,
        transcriptPath: String? = nil, archiveSHA256: String? = nil, members: [String]? = nil,
        quarantinedPaths: [String]? = nil, detectedAt: Date
    ) {
        self.sessionID = sessionID
        self.reason = reason
        self.detail = detail
        self.lastSeq = lastSeq
        self.transcriptPath = transcriptPath
        self.archiveSHA256 = archiveSHA256
        self.members = members
        self.quarantinedPaths = quarantinedPaths
        self.detectedAt = detectedAt
    }
}

/// The quarantine index: `sessions/.quarantine/<id>.json`, one record per session. Records are
/// never removed by Nucleic (lifting one is an owner action); a second finding for the same
/// session is folded into the existing record (earliest `detectedAt`, reasons and paths kept).
enum SessionStorageQuarantineIndex {
    static let directoryName = ".quarantine"

    static func directory(sessionsRoot root: URL) -> URL {
        root.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func recordURL(sessionID: String, sessionsRoot root: URL) -> URL {
        directory(sessionsRoot: root).appendingPathComponent("\(sessionID).json", isDirectory: false)
    }

    static func contains(sessionID: String, sessionsRoot root: URL) -> Bool {
        FileManager.default.fileExists(atPath: recordURL(sessionID: sessionID, sessionsRoot: root).path)
    }

    static func load(sessionsRoot root: URL) -> [String: SessionStorageQuarantineRecord] {
        let dir = directory(sessionsRoot: root)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var records: [String: SessionStorageQuarantineRecord] = [:]
        for name in names where name.hasSuffix(".json") {
            let id = String(name.dropLast(".json".count))
            let url = dir.appendingPathComponent(name)
            // An unreadable record still quarantines its session: presence is what counts.
            records[id] = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(SessionStorageQuarantineRecord.self, from: $0) }
                ?? SessionStorageQuarantineRecord(
                    sessionID: id, reason: "unreadable record", detectedAt: Date(timeIntervalSince1970: 0))
        }
        return records
    }

    static func add(_ record: SessionStorageQuarantineRecord, sessionsRoot root: URL) throws {
        let fm = FileManager.default
        let dir = directory(sessionsRoot: root)
        // Never (re)create the sessions root itself: a root moved away by a Chat Storage move must
        // stay absent, or "Move Back" finds its old place occupied by `.quarantine/` alone.
        guard SessionStorageIntegrityScanner.rootExists(root) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        let url = recordURL(sessionID: record.sessionID, sessionsRoot: root)
        var merged = record
        if let data = try? Data(contentsOf: url),
           let existing = try? decoder.decode(SessionStorageQuarantineRecord.self, from: data)
        {
            merged = existing
            if !existing.reason.split(separator: "+").contains(Substring(record.reason)) {
                merged.reason = existing.reason + "+" + record.reason
            }
            merged.detail = [existing.detail, record.detail].compactMap { $0 }.joined(separator: " | ")
            merged.lastSeq = existing.lastSeq ?? record.lastSeq
            merged.transcriptPath = existing.transcriptPath ?? record.transcriptPath
            merged.archiveSHA256 = existing.archiveSHA256 ?? record.archiveSHA256
            merged.members = existing.members ?? record.members
            let paths = (existing.quarantinedPaths ?? []) + (record.quarantinedPaths ?? [])
            merged.quarantinedPaths = paths.isEmpty ? nil : paths
            merged.detectedAt = min(existing.detectedAt, record.detectedAt)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(merged).write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// The scan itself, off the main actor and free of `AppStore` so tests can drive it over a
/// synthetic session list.
enum SessionStorageIntegrityScanner {
    struct Candidate: Sendable, Equatable {
        let id: String
        let lastSeq: UInt64
        let transcriptPath: String

        var transcriptURL: URL { URL(fileURLWithPath: transcriptPath) }
        var sessionDir: URL { transcriptURL.deletingLastPathComponent() }
    }

    struct Result: Sendable {
        /// Every quarantined id under the scanned roots (old records and new findings).
        var quarantined: Set<String> = []
        var newFindings: [SessionStorageQuarantineRecord] = []
        /// Storage entries with no session row (O3) — reported, never touched.
        var orphans: [String] = []
        var listingsComputed = 0
        var cacheHits = 0
        /// Sessions the launch reconcile changed or would change.
        var reconciled = 0
        /// Candidates whose sessions root does not exist (moved away, or an unmounted drive):
        /// reported as missing, never quarantined, and nothing is written under that root.
        var rootMissing: [String] = []
    }

    /// Whether `root` exists as a directory (a link to one counts, as the work-directory code
    /// allows). The scan writes nothing under a root for which this is false.
    static func rootExists(_ root: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The cached archive listings, `sessions/.integrity-scan-v1.json`: per session id, the
    /// archive's (size, mtime, inode) and whether its listing holds the transcript. A key that no
    /// longer matches is re-listed.
    struct Cache: Codable, Sendable, Equatable {
        struct Entry: Codable, Sendable, Equatable {
            var size: UInt64
            var mtime: Double
            var inode: UInt64
            var transcriptListed: Bool
        }

        var version = 1
        var archives: [String: Entry] = [:]
    }

    static let cacheName = ".integrity-scan-v1.json"

    /// The sessions whose transcript must exist: not scratch chats, not moved to another Mac,
    /// with at least one event, in the canonical `sessions/<id>/` layout.
    static func candidates(from sessions: [Session], ephemeralProjectID: ProjectID) -> [Candidate] {
        sessions.compactMap { session in
            guard session.projectID != ephemeralProjectID, session.movedToDeviceID == nil,
                  session.lastSeq > 0,
                  URL(fileURLWithPath: session.transcriptPath).deletingLastPathComponent()
                    .lastPathComponent == session.id.rawValue
            else { return nil }
            return Candidate(
                id: session.id.rawValue, lastSeq: session.lastSeq,
                transcriptPath: session.transcriptPath)
        }
    }

    /// Reconcile every session under `roots` (the launch scan; report-only while archive
    /// mutations are off), then check each candidate's transcript. `writable` false (a read-only
    /// data root) writes neither records nor the cache.
    static func run(
        roots: Set<URL>, candidates: [Candidate], knownIDs: Set<String>,
        scopes: [String: SessionStorageArchiver.ReconcileScope], writable: Bool, now: Date
    ) -> Result {
        var result = Result()
        for root in roots.sorted(by: { $0.path < $1.path }) {
            let quarantined = SessionStorageQuarantineIndex.load(sessionsRoot: root)
            var rootScopes = scopes
            for id in quarantined.keys where rootScopes[id] == .full { rootScopes[id] = .leftovers }
            let reports = SessionStorageArchiver.reconcileSessionsRoot(
                root, scopes: rootScopes, fallback: .reportOnly)
            result.reconciled += reports.values.filter { !$0.isClean }.count
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            let orphanIDs = Set(entries.compactMap(SessionStorageArchiver.sessionID(forStorageEntry:)))
                .subtracting(knownIDs)
            result.orphans.append(contentsOf: orphanIDs)
        }
        let scanned = check(candidates: candidates, writable: writable, now: now)
        result.newFindings = scanned.newFindings
        result.listingsComputed = scanned.listingsComputed
        result.cacheHits = scanned.cacheHits
        result.rootMissing = scanned.rootMissing
        for root in roots {
            result.quarantined.formUnion(SessionStorageQuarantineIndex.load(sessionsRoot: root).keys)
        }
        result.quarantined.formUnion(scanned.quarantined)
        return result
    }

    /// The transcript check alone (no reconcile).
    static func check(candidates: [Candidate], writable: Bool, now: Date) -> Result {
        var result = Result()
        let byRoot = Dictionary(grouping: candidates) { $0.sessionDir.deletingLastPathComponent().path }
        for (rootPath, group) in byRoot.sorted(by: { $0.key < $1.key }) {
            let root = URL(fileURLWithPath: rootPath, isDirectory: true)
            // A missing root holds neither records nor a cache to write: writing either would
            // re-create the root (and block "Move Back" onto it). Report its chats, touch nothing.
            guard rootExists(root) else {
                result.rootMissing.append(contentsOf: group.map(\.id).sorted())
                continue
            }
            let cacheURL = root.appendingPathComponent(cacheName, isDirectory: false)
            let previous = (try? Data(contentsOf: cacheURL))
                .flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
                .flatMap { $0.version == 1 ? $0 : nil } ?? Cache()
            var cache = Cache()
            let existing = SessionStorageQuarantineIndex.load(sessionsRoot: root)
            for candidate in group.sorted(by: { $0.id < $1.id }) {
                if existing[candidate.id] != nil {
                    result.quarantined.insert(candidate.id)
                    continue
                }
                let transcriptName = candidate.transcriptURL.lastPathComponent
                if SessionStorageArchiver.memberKind(atPath: candidate.transcriptPath) == .regular {
                    continue
                }
                let archive = SessionStorageArchiver.archiveURL(forSessionDir: candidate.sessionDir)
                var listing: Set<String>?
                var listed = false
                if let key = archiveKey(archive) {
                    if let hit = previous.archives[candidate.id], hit.size == key.size,
                       hit.mtime == key.mtime, hit.inode == key.inode
                    {
                        listed = hit.transcriptListed
                        cache.archives[candidate.id] = hit
                        result.cacheHits += 1
                    } else if let names = try? SessionStorageArchiver.normalizedListing(archive) {
                        listing = names
                        listed = names.contains(candidate.id + "/" + transcriptName)
                        var entry = key
                        entry.transcriptListed = listed
                        cache.archives[candidate.id] = entry
                        result.listingsComputed += 1
                    }
                }
                if listed { continue }

                let hasArchive = FileManager.default.fileExists(atPath: archive.path)
                if hasArchive, listing == nil {
                    listing = try? SessionStorageArchiver.normalizedListing(archive)
                }
                let dirMembers = (try? FileManager.default.contentsOfDirectory(
                    atPath: candidate.sessionDir.path))?.map { candidate.id + "/" + $0 }
                let reason: String
                if hasArchive {
                    reason = listing == nil
                        ? "missingTranscript: the archive cannot be listed"
                        : "missingTranscript: the archive does not hold \(transcriptName)"
                } else if dirMembers != nil {
                    reason = "missingTranscript: the directory has no \(transcriptName)"
                } else {
                    reason = "noStorage: neither a directory nor an archive"
                }
                let record = SessionStorageQuarantineRecord(
                    sessionID: candidate.id, reason: reason, lastSeq: candidate.lastSeq,
                    transcriptPath: candidate.transcriptPath,
                    archiveSHA256: hasArchive
                        ? try? SessionStorageArchiver.sha256Hex(ofFileAtPath: archive.path) : nil,
                    members: (listing.map { Array($0) } ?? dirMembers)?.sorted(),
                    detectedAt: now)
                if writable { try? SessionStorageQuarantineIndex.add(record, sessionsRoot: root) }
                result.newFindings.append(record)
                result.quarantined.insert(candidate.id)
            }
            if writable, cache != previous {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try? encoder.encode(cache).write(to: cacheURL, options: .atomic)
            }
        }
        return result
    }

    private static func archiveKey(_ archive: URL) -> Cache.Entry? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: archive.path),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return nil }
        return Cache.Entry(
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            mtime: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            transcriptListed: false)
    }

    private static let failureLogLock = NSLock()
    nonisolated(unsafe) private static var failureLogged = false

    /// True the first time only: the "could not load sessions" line is logged once per process.
    static func claimFailureLog() -> Bool {
        failureLogLock.lock()
        defer { failureLogLock.unlock() }
        guard !failureLogged else { return false }
        failureLogged = true
        return true
    }
}
