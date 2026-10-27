import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The orphan-session inventory (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` O3): storage entries
/// under `sessions/` that no DB row owns. 23 header-only session directories were found leaking.
///
/// The inventory is a dry run by default and never deletes. A missing row plus a header-only
/// transcript makes an entry a *candidate*, not proof: it becomes *proven unowned* only when every
/// ownership check comes back clean, and any check that could not be answered (a failed query)
/// makes ownership unknown for the whole report. Only proven-unowned entries are quarantined, by
/// a same-filesystem atomic rename into `sessions/.orphans/` after a durable manifest is written;
/// anything with native Claude/Codex/Grok history, an archive or staging counterpart, lineage, a
/// transfer, a quarantine record, a live holder or an external hold stays where it is and is
/// reported with its reasons. Records carry identities, sizes, timestamps and reasons — never
/// transcript contents.
enum SessionOrphanInventory {
    static let quarantineDirectoryName = ".orphans"
    /// The most bytes of a transcript the header-only probe reads.
    static let probeLimit = 1 << 20
    /// The most directory entries the size walk visits before it gives up (and the entry is
    /// treated as ambiguous).
    static let walkLimit = 100_000

    // MARK: - Inputs

    /// What the DB, the controllers and the other owners say about session ids, captured on the
    /// main actor. The same shape is re-captured for the revalidation before any move.
    struct Ownership: Sendable, Equatable {
        /// Every session row id (including archived, moved-away and ephemeral).
        var rowIDs: Set<String> = []
        /// Ids named by a row's `parentSessionID` / `spawnedBySessionID` / `rootSpawnedBySessionID`.
        var lineageIDs: Set<String> = []
        /// Ids with an active transfer lock.
        var transferringIDs: Set<String> = []
        /// Ids with a live controller, hydration, maintenance task, pin or the open selection.
        var liveIDs: Set<String> = []
        /// Ids another owner holds (retention refs, operation journals): id → reason.
        var holds: [String: String] = [:]
        /// A query that failed. Anything non-empty makes ownership unknown: nothing is moved.
        var queryFailures: [String] = []
        /// False for a read-only data root (`DataRootFormatVersion`): no move happens.
        var writable = true
    }

    // MARK: - Outputs

    enum TranscriptState: String, Codable, Sendable {
        case absent, headerOnly, hasEvents, unreadable
    }

    enum Disposition: String, Codable, Sendable {
        /// Every check clean: eligible for quarantine.
        case provenUnowned
        /// Not proven: stays, reported with its reasons.
        case ambiguous
    }

    struct Member: Codable, Sendable, Equatable {
        var name: String
        var kind: String
        var bytes: UInt64
        var mtime: Double
        var inode: UInt64
        var device: UInt64
        var truncated: Bool
    }

    struct Entry: Codable, Sendable, Equatable {
        var sessionID: String
        var members: [Member]
        var transcript: TranscriptState
        var disposition: Disposition
        var reasons: [String]

        var totalBytes: UInt64 { members.reduce(0) { $0 + $1.bytes } }
    }

    struct Report: Sendable {
        var entries: [Entry] = []
        var rootsScanned = 0
        /// Set when ownership could not be established (a query failure): `entries` are then all
        /// ambiguous.
        var ownershipUnknown = false

        var provenUnowned: [Entry] { entries.filter { $0.disposition == .provenUnowned } }
        var ambiguous: [Entry] { entries.filter { $0.disposition == .ambiguous } }
    }

    /// `sessions/.orphans/<stamp>-<id>.manifest.json`.
    struct Manifest: Codable, Sendable, Equatable {
        var version = 1
        var sessionID: String
        var originalPath: String
        var quarantinePath: String
        var transcript: TranscriptState
        var members: [Member]
        var reasons: [String]
        var quarantinedAt: Date
    }

    // MARK: - Scan

    /// Inventory one or more sessions roots. Read-only.
    static func scan(roots: [URL], ownership: Ownership) -> Report {
        var report = Report()
        for root in Set(roots.map(\.standardizedFileURL)).sorted(by: { $0.path < $1.path }) {
            report.rootsScanned += 1
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            var groups: [String: [String]] = [:]
            for name in names {
                guard let id = SessionStorageArchiver.sessionID(forStorageEntry: name),
                      !ownership.rowIDs.contains(id)
                else { continue }
                groups[id, default: []].append(name)
            }
            for (id, members) in groups.sorted(by: { $0.key < $1.key }) {
                report.entries.append(
                    classify(id: id, memberNames: members.sorted(), root: root, ownership: ownership))
            }
        }
        report.ownershipUnknown = !ownership.queryFailures.isEmpty
        return report
    }

    static func classify(
        id: String, memberNames: [String], root: URL, ownership: Ownership
    ) -> Entry {
        var reasons: [String] = []
        var clean = true
        func ambiguous(_ reason: String) {
            clean = false
            reasons.append(reason)
        }

        if !ownership.queryFailures.isEmpty {
            ambiguous("ownership unknown: " + ownership.queryFailures.sorted().joined(separator: "; "))
        }
        if !ownership.writable { ambiguous("data root is read-only") }
        if ownership.rowIDs.contains(id) { ambiguous("a session row owns this id") }
        if ownership.lineageIDs.contains(id) { ambiguous("referenced by worker lineage") }
        if ownership.transferringIDs.contains(id) { ambiguous("active transfer") }
        if ownership.liveIDs.contains(id) { ambiguous("live controller, writer or reader") }
        if let hold = ownership.holds[id] { ambiguous("held: \(hold)") }
        if SessionStorageQuarantineIndex.contains(sessionID: id, sessionsRoot: root) {
            ambiguous("has an integrity-scan quarantine record")
        }

        let dirName = id
        var members: [Member] = []
        var transcript = TranscriptState.absent
        for name in memberNames {
            let url = root.appendingPathComponent(name)
            let member = describe(url, name: name)
            members.append(member)
            if name != dirName {
                ambiguous(name.hasSuffix(".tar.gz")
                    ? "has an archive counterpart (\(name))"
                    : "has a transient staging entry (\(name))")
            } else if member.kind != "directory" {
                ambiguous("entry is a \(member.kind), not a plain directory")
            } else if member.truncated {
                ambiguous("directory too large to inspect completely")
            } else {
                let inspected = inspectDirectory(url)
                transcript = inspected.transcript
                if inspected.nativeHistory { ambiguous("holds native agent history (claude-home content)") }
                else if inspected.otherContent { ambiguous("holds content beyond the transcript and its sidecars") }
                switch inspected.transcript {
                case .headerOnly, .absent: break
                case .hasEvents: ambiguous("transcript has events")
                case .unreadable: ambiguous("transcript unreadable")
                }
            }
        }
        if !memberNames.contains(dirName) { ambiguous("no live directory to quarantine") }

        return Entry(
            sessionID: id, members: members, transcript: transcript,
            disposition: clean ? .provenUnowned : .ambiguous,
            reasons: clean ? ["no row, header-only or absent transcript, no counterparts or holders"] : reasons)
    }

    private struct Inspection {
        var transcript = TranscriptState.absent
        var otherContent = false
        var nativeHistory = false
    }

    private static func inspectDirectory(_ dir: URL) -> Inspection {
        var result = Inspection()
        let fm = FileManager.default
        let transcriptURL = dir.appendingPathComponent("transcript.jsonl")
        switch kind(of: transcriptURL.path) {
        case nil: result.transcript = .absent
        case "file": result.transcript = probeTranscript(transcriptURL)
        default: result.transcript = .unreadable
        }
        guard let walker = fm.enumerator(atPath: dir.path) else {
            result.transcript = .unreadable
            return result
        }
        var visited = 0
        for case let relative as String in walker {
            visited += 1
            if visited > walkLimit { result.otherContent = true; break }
            let kindName = kind(of: dir.appendingPathComponent(relative).path)
            if kindName == "directory" { continue }
            let top = relative.split(separator: "/").first.map(String.init) ?? relative
            if relative == top, top.hasPrefix("transcript"), kindName == "file" { continue }
            if top == "claude-home" { result.nativeHistory = true } else { result.otherContent = true }
        }
        return result
    }

    /// `.headerOnly` when the file holds at most one non-blank line; more than `probeLimit` bytes
    /// is taken as events without reading further. Content is inspected only to count lines.
    static func probeTranscript(_ url: URL) -> TranscriptState {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: probeLimit) else { return .unreadable }
        var lines = 0
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true)
        where line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) {
            lines += 1
            if lines > 1 { return .hasEvents }
        }
        if data.count >= probeLimit { return .hasEvents }
        return .headerOnly
    }

    // MARK: - Quarantine

    struct QuarantineOutcome: Sendable {
        var moved: [Manifest] = []
        var skipped: [(sessionID: String, reason: String)] = []
    }

    /// Move the proven-unowned entries of `report` into `sessions/.orphans/`. `fresh` is a
    /// re-captured ownership snapshot taken immediately before (the maintenance-barrier
    /// revalidation): each entry is re-classified against it and must still be proven-unowned
    /// with an identical member fingerprint, and must hold the per-directory archiver lock.
    static func quarantine(
        report: Report, roots: [URL], fresh: Ownership, now: Date
    ) -> QuarantineOutcome {
        var outcome = QuarantineOutcome()
        let fm = FileManager.default
        let standardRoots = Set(roots.map(\.standardizedFileURL))
        for entry in report.provenUnowned {
            guard fresh.writable else {
                outcome.skipped.append((entry.sessionID, "data root is read-only"))
                continue
            }
            guard let root = standardRoots.first(where: { root in
                fm.fileExists(atPath: root.appendingPathComponent(entry.sessionID).path)
            }) else {
                outcome.skipped.append((entry.sessionID, "directory vanished"))
                continue
            }
            let dir = root.appendingPathComponent(entry.sessionID, isDirectory: true)
            let lock = SessionStorageArchiver.lock(for: dir)
            guard lock.try() else {
                outcome.skipped.append((entry.sessionID, "storage lock busy"))
                continue
            }
            defer { lock.unlock() }

            // Staging names mean a hydration/restore may be in flight: never move underneath one.
            let current = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            let names = current.filter { SessionStorageArchiver.sessionID(forStorageEntry: $0) == entry.sessionID }
                .sorted()
            if names.contains(where: { $0 == ".\(entry.sessionID).read" || $0 == ".\(entry.sessionID).restore" }) {
                outcome.skipped.append((entry.sessionID, "staged read/restore present"))
                continue
            }
            let again = classify(
                id: entry.sessionID, memberNames: names, root: root, ownership: fresh)
            guard again.disposition == .provenUnowned else {
                outcome.skipped.append((entry.sessionID, "revalidation: " + again.reasons.joined(separator: "; ")))
                continue
            }
            guard again.members == entry.members else {
                outcome.skipped.append((entry.sessionID, "revalidation: storage changed since the scan"))
                continue
            }

            let stamp = stampString(now)
            let holding = root.appendingPathComponent(quarantineDirectoryName, isDirectory: true)
            let destination = holding.appendingPathComponent("\(stamp)-\(entry.sessionID)", isDirectory: true)
            let manifestURL = holding.appendingPathComponent("\(stamp)-\(entry.sessionID).manifest.json")
            let manifest = Manifest(
                sessionID: entry.sessionID, originalPath: dir.path, quarantinePath: destination.path,
                transcript: again.transcript, members: again.members, reasons: again.reasons,
                quarantinedAt: now)
            do {
                try fm.createDirectory(at: holding, withIntermediateDirectories: true)
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: holding.path)
                guard !fm.fileExists(atPath: destination.path) else {
                    outcome.skipped.append((entry.sessionID, "destination exists"))
                    continue
                }
                try writeDurably(manifest, to: manifestURL)
                // Same filesystem (a sibling directory under the sessions root): one atomic rename.
                try fm.moveItem(at: dir, to: destination)
                outcome.moved.append(manifest)
            } catch {
                outcome.skipped.append((entry.sessionID, "move failed: \(error)"))
            }
        }
        return outcome
    }

    // MARK: - Helpers

    static func stampString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    /// Write via a temp sibling, fsync it, then rename it into place.
    static func writeDurably(_ manifest: Manifest, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            if rename(temp.path, url.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// "file", "directory", "symlink", "other", or nil when nothing is there (never follows links).
    private static func kind(of path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return "file"
        case S_IFDIR: return "directory"
        case S_IFLNK: return "symlink"
        default: return "other"
        }
    }

    private static func describe(_ url: URL, name: String) -> Member {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return Member(name: name, kind: "missing", bytes: 0, mtime: 0, inode: 0, device: 0, truncated: false)
        }
        let kindName = kind(of: url.path) ?? "other"
        var bytes = UInt64(max(0, info.st_size))
        var truncated = false
        if kindName == "directory", let walker = FileManager.default.enumerator(atPath: url.path) {
            var visited = 0
            bytes = 0
            for case let relative as String in walker {
                visited += 1
                if visited > walkLimit { truncated = true; break }
                var child = stat()
                if lstat(url.appendingPathComponent(relative).path, &child) == 0,
                   (child.st_mode & S_IFMT) == S_IFREG
                {
                    bytes += UInt64(max(0, child.st_size))
                }
            }
        }
        #if canImport(Darwin)
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        #else
        let mtime = Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9
        #endif
        return Member(
            name: name, kind: kindName, bytes: bytes, mtime: mtime, inode: UInt64(info.st_ino),
            device: UInt64(bitPattern: Int64(info.st_dev)), truncated: truncated)
    }
}
