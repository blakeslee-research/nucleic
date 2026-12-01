import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// The role a followed session's directory holds (B9 W4): one per session, so a switch between a
/// mirror and a staged standby is a role flip over the same state, never a move.
public enum HydrangeaLaneSessionRole: String, Codable, Sendable, Equatable {
    case mirror
    case standby
}

/// `sessions/<name>/backups/hold.json` (B9 W4, owner decision 2026-11-08): while it is there, the
/// backups of the session it names that it covers are exempt from the 14-day / 1 GiB pruning, until
/// the user acknowledges them (the app removes it, `releaseBackups`). Written when a returning
/// superseded owner becomes a mirror of its former session, so its uncommitted work, which that
/// mirror's first reset backs up before it overwrites it, is never pruned unseen.
public struct HydrangeaLaneBackupHold: Codable, Sendable, Equatable {
    /// Why, for the Mesh Viewer: "uncommitted work of this Mac's former session".
    public var reason: String
    /// When the hold was placed.
    public var since: Date
    /// Backups taken up to this instant are held (dated by the milliseconds that open their
    /// directory's name, `<ms>-<opSeq>-<uuid8>`); nil holds every backup of the session, present
    /// and future, until released.
    public var through: Date?
    /// The device that ran the session before it was superseded (this Mac), when known.
    public var formerOwnerDeviceID: String?

    public init(reason: String, since: Date, through: Date? = nil, formerOwnerDeviceID: String? = nil) {
        self.reason = reason
        self.since = since
        self.through = through
        self.formerOwnerDeviceID = formerOwnerDeviceID
    }

    /// Whether the backup directory `call` (`<ms>-<opSeq>-<uuid8>`) is held.
    public func holds(_ call: String) -> Bool {
        guard let through else { return true }
        guard let ms = call.split(separator: "-").first.flatMap({ Int64($0) }) else { return true }
        return Date(timeIntervalSince1970: Double(ms) / 1000) <= through
    }
}

/// Where every followed session's lane keeps its state on this node (B9 W4): the one path
/// resolver for mirror and staged-standby state, which lived apart before (`mirrors/<id>`,
/// `staged/<id>`, and the mirror backups under `mirror-backup/<id>`).
///
/// ```
/// <convergence>/sessions/<name>/                 name: HydrangeaLanePlacement.directoryName(id)
///     state/                                     the replica's stateRoot
///         lane.json, apply-intent.json, undo/, native/, seed batches
///         role.json                              {"role": "mirror" | "standby"}, written atomically
///         mirror.json | staging.json             the role's record
///         tree/                                  a mirror's tree when the host places no lanes
///     backups/                                   a mirror's verified backups; outlive the state
///         <ms>-<opSeq>-<uuid8>/<path>
///         hold.json                              HydrangeaLaneBackupHold, while one is placed
/// <convergence>/sessions/<name>.kept-<ms>/state/ a mirror record kept for a tree whose removal
///                                                was put off, or state another role made way for
/// ```
///
/// Every reader enumerates by role (`states(_:)`), so a mirror sweep never sees a standby's state
/// and the other way round; removing a lane's state removes `state/` only, never its backups.
struct HydrangeaLaneSessionDirectories: Sendable {
    static let sessionsDirectory = "sessions"
    static let stateDirectory = "state"
    static let backupsDirectory = "backups"
    static let roleFile = "role.json"
    static let holdFile = "hold.json"
    static let mirrorRecordFile = "mirror.json"
    static let stagingRecordFile = "staging.json"
    static let keptInfix = ".kept-"
    /// The layout before B9 W4, migrated once (`migrate`) and still read by `recordedTreeOwner`.
    static let legacyMirrors = "mirrors"
    static let legacyStaged = "staged"
    static let legacyBackups = "mirror-backup"

    /// `<durabilityStoreRoot>/convergence`, the lanes' environment root.
    let root: URL

    init(root: URL) { self.root = root }

    var sessionsRoot: URL { root.appendingPathComponent(Self.sessionsDirectory, isDirectory: true) }

    static func name(_ session: SessionID) -> String {
        HydrangeaLanePlacement.directoryName(session.rawValue)
    }

    func directory(named name: String) -> URL {
        sessionsRoot.appendingPathComponent(name, isDirectory: true)
    }

    func directory(_ session: SessionID) -> URL { directory(named: Self.name(session)) }

    /// The replica's stateRoot for `session`, whichever role holds it.
    func state(_ session: SessionID) -> URL { state(named: Self.name(session)) }

    func state(named name: String) -> URL {
        directory(named: name).appendingPathComponent(Self.stateDirectory, isDirectory: true)
    }

    /// Where a mirror of `session` backs up local versions (`LaneReplicaOptions.backupRoot`).
    func backups(_ session: SessionID) -> URL { backups(named: Self.name(session)) }

    func backups(named name: String) -> URL {
        directory(named: name).appendingPathComponent(Self.backupsDirectory, isDirectory: true)
    }

    /// A fresh kept slot for `session` (`<name>.kept-<ms>/state`), never one that exists.
    func keptState(_ session: SessionID, at now: Date) -> URL {
        keptState(named: Self.name(session), at: now)
    }

    func keptState(named name: String, at now: Date) -> URL {
        let fm = FileManager.default
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        var candidate = "\(name)\(Self.keptInfix)\(ms)"
        var suffix = 1
        while fm.fileExists(atPath: directory(named: candidate).path) {
            candidate = "\(name)\(Self.keptInfix)\(ms)-\(suffix)"
            suffix += 1
        }
        return state(named: candidate)
    }

    /// The session directory name a state directory belongs to (`sessions/<name>/state`). The
    /// name collectMirrors and the set-down bookkeeping key by.
    static func name(ofState state: URL) -> String {
        let standardized = state.standardizedFileURL
        if standardized.lastPathComponent == stateDirectory {
            return standardized.deletingLastPathComponent().lastPathComponent
        }
        // A legacy state directory is its own name.
        return standardized.lastPathComponent
    }

    static func isKept(_ name: String) -> Bool { name.contains(keptInfix) }

    /// The session a state directory belongs to: its lane state's subject, else its session
    /// directory's name (`name(ofState:)`, a kept slot's suffix dropped), which keeps a plain ID
    /// as it is.
    static func session(atState state: URL) -> SessionID {
        if let data = try? Data(contentsOf: state.appendingPathComponent("lane.json")),
            let saved = try? JSONDecoder().decode(LaneReplicaState.self, from: data),
            case .session(let id) = saved.subject
        {
            return id
        }
        let name = Self.name(ofState: state)
        return SessionID(rawValue: name.range(of: keptInfix).map { String(name[..<$0.lowerBound]) } ?? name)
    }

    // MARK: - The role marker

    /// The role the state directory holds: its marker, else (a directory from before the marker)
    /// the one record it holds; nil when it holds neither or, unmarked, both.
    static func role(atState state: URL) -> HydrangeaLaneSessionRole? {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: state.appendingPathComponent(roleFile)),
            let marker = try? JSONDecoder().decode(RoleMarker.self, from: data)
        {
            return marker.role
        }
        let mirror = fm.fileExists(atPath: state.appendingPathComponent(mirrorRecordFile).path)
        let staged = fm.fileExists(atPath: state.appendingPathComponent(stagingRecordFile).path)
        switch (mirror, staged) {
        case (true, false): return .mirror
        case (false, true): return .standby
        default: return nil
        }
    }

    /// Marks the state directory as `role`'s, atomically (a temp file and a rename). The records'
    /// own writes call this, so a record never stands under another role's marker.
    static func writeRole(_ role: HydrangeaLaneSessionRole, atState state: URL) {
        try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(RoleMarker(role: role)) else { return }
        try? data.write(to: state.appendingPathComponent(roleFile), options: .atomic)
    }

    private struct RoleMarker: Codable {
        var role: HydrangeaLaneSessionRole
    }

    /// Every state directory of `role` under `sessions/`, kept slots included, sorted by name;
    /// with `includingLegacy`, the not yet migrated `mirrors/` or `staged/` directories after them
    /// (for readers that run before the lanes start, `recordedTreeOwner`).
    func states(
        _ role: HydrangeaLaneSessionRole, includingLegacy: Bool = false
    ) -> [(name: String, state: URL)] {
        let fm = FileManager.default
        var found: [(name: String, state: URL)] = []
        for name in ((try? fm.contentsOfDirectory(atPath: sessionsRoot.path)) ?? []).sorted() {
            let state = self.state(named: name)
            guard Self.role(atState: state) == role else { continue }
            found.append((name, state))
        }
        guard includingLegacy else { return found }
        let legacy = root.appendingPathComponent(
            role == .mirror ? Self.legacyMirrors : Self.legacyStaged, isDirectory: true)
        for name in ((try? fm.contentsOfDirectory(atPath: legacy.path)) ?? []).sorted() {
            let state = legacy.appendingPathComponent(name, isDirectory: true)
            guard Self.role(atState: state) == role else { continue }
            found.append((name, state))
        }
        return found
    }

    // MARK: - Backups and holds

    func backupHold(_ session: SessionID) -> HydrangeaLaneBackupHold? {
        backupHold(named: Self.name(session))
    }

    func backupHold(named name: String) -> HydrangeaLaneBackupHold? {
        let url = backups(named: name).appendingPathComponent(Self.holdFile)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // A hold that does not decode still holds: nothing is pruned on a guess.
        return (try? decoder.decode(HydrangeaLaneBackupHold.self, from: data))
            ?? HydrangeaLaneBackupHold(reason: "unreadable hold", since: .distantPast)
    }

    /// Places (or replaces) `hold` on `session`'s backups, atomically.
    @discardableResult
    func holdBackups(_ session: SessionID, _ hold: HydrangeaLaneBackupHold) -> Bool {
        let directory = backups(session)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(hold) else { return false }
        return (try? data.write(to: directory.appendingPathComponent(Self.holdFile), options: .atomic))
            != nil
    }

    /// The user acknowledged `session`'s held backups: pruning applies to them again.
    func releaseBackups(_ session: SessionID) {
        try? FileManager.default.removeItem(
            at: backups(session).appendingPathComponent(Self.holdFile))
    }

    /// Every backup call directory a pruner may consider, by session: `sessions/*/backups/*`
    /// (never `hold.json`) and what the migration left under `mirror-backup/*`, with the session's
    /// hold.
    func backupCalls() -> [(call: URL, held: Bool)] {
        let fm = FileManager.default
        var calls: [(call: URL, held: Bool)] = []
        for name in ((try? fm.contentsOfDirectory(atPath: sessionsRoot.path)) ?? []).sorted() {
            let pool = backups(named: name)
            let hold = backupHold(named: name)
            for call in ((try? fm.contentsOfDirectory(atPath: pool.path)) ?? []).sorted()
            where call != Self.holdFile {
                calls.append((pool.appendingPathComponent(call, isDirectory: true),
                    hold?.holds(call) == true))
            }
        }
        let legacy = root.appendingPathComponent(Self.legacyBackups, isDirectory: true)
        for name in ((try? fm.contentsOfDirectory(atPath: legacy.path)) ?? []).sorted() {
            let pool = legacy.appendingPathComponent(name, isDirectory: true)
            for call in ((try? fm.contentsOfDirectory(atPath: pool.path)) ?? []).sorted() {
                calls.append((pool.appendingPathComponent(call, isDirectory: true), false))
            }
        }
        return calls
    }

    /// Removes what holds nothing any more: an empty `backups/` (no call, no hold), then a session
    /// directory left with nothing in it, and an emptied `mirror-backup/<name>`. Never a state
    /// directory, never a file.
    func removeEmptyDirectories() {
        let fm = FileManager.default
        func isEmpty(_ url: URL) -> Bool {
            (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true
        }
        for name in (try? fm.contentsOfDirectory(atPath: sessionsRoot.path)) ?? [] {
            let pool = backups(named: name)
            if isEmpty(pool) { try? fm.removeItem(at: pool) }
            let directory = self.directory(named: name)
            if isEmpty(directory) { try? fm.removeItem(at: directory) }
        }
        let legacy = root.appendingPathComponent(Self.legacyBackups, isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: legacy.path)) ?? [] {
            let pool = legacy.appendingPathComponent(name, isDirectory: true)
            if isEmpty(pool) { try? fm.removeItem(at: pool) }
        }
        if isEmpty(legacy) { try? fm.removeItem(at: legacy) }
    }

    // MARK: - Migration from the layout before B9 W4

    /// What one session's migration did: a line each, logged once.
    struct Migration: Sendable, Equatable {
        /// The session directory name (`directoryName(id)`, or a kept slot's).
        var name: String
        /// `<from> -> <to>`, relative to the root, for what moved.
        var moved: [String] = []
        /// What could not move, with why; each left where it was.
        var failed: [String] = []

        var line: String {
            var line = "lanes: session state \(name): "
            if !moved.isEmpty { line += "moved " + moved.joined(separator: ", ") }
            if !failed.isEmpty {
                if !moved.isEmpty { line += "; " }
                line += "could not move " + failed.joined(separator: ", ") + "; left in place"
            }
            return line
        }
    }

    /// Moves the layout before B9 W4 into `sessions/` by rename (one volume: everything is under
    /// the root), once: `staged/<name>` first (the promotable copy wins a collision), then
    /// `mirrors/<name>` (and its `.kept-` slots), then `mirror-backup/<name>`. A mirror whose slot
    /// is taken goes to a kept slot, which the mirror sweep collects as it does a kept record. Each
    /// moved state directory is marked with its role, a fallback tree inside it has its git link
    /// repaired and its record's tree path rewritten. What cannot move (the slot is taken by a
    /// staged lane's state, the rename fails) stays where it is and is reported with its error;
    /// nothing is ever deleted except a legacy root left empty. Idempotent: a second run finds
    /// nothing to move and reports nothing.
    func migrate(now: Date) -> [Migration] {
        let fm = FileManager.default
        var migrations: [String: Migration] = [:]
        func note(_ name: String, moved: String? = nil, failed: String? = nil) {
            var migration = migrations[name] ?? Migration(name: name)
            if let moved { migration.moved.append(moved) }
            if let failed { migration.failed.append(failed) }
            migrations[name] = migration
        }
        func relative(_ url: URL) -> String {
            let base = root.standardizedFileURL.path
            let path = url.standardizedFileURL.path
            return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
        }

        let legacyStaged = root.appendingPathComponent(Self.legacyStaged, isDirectory: true)
        for name in ((try? fm.contentsOfDirectory(atPath: legacyStaged.path)) ?? []).sorted() {
            let source = legacyStaged.appendingPathComponent(name, isDirectory: true)
            guard Self.isDirectory(source) else { continue }
            let target = state(named: name)
            if fm.fileExists(atPath: target.path) {
                note(name, failed: "\(relative(source)) (\(relative(target)) already exists)")
                continue
            }
            if let error = Self.move(source, to: target) {
                note(name, failed: "\(relative(source)) (\(error))")
                continue
            }
            Self.settle(target, from: source, role: .standby)
            note(name, moved: "\(relative(source)) -> \(relative(target))")
        }

        let legacyMirrors = root.appendingPathComponent(Self.legacyMirrors, isDirectory: true)
        for name in ((try? fm.contentsOfDirectory(atPath: legacyMirrors.path)) ?? []).sorted() {
            let source = legacyMirrors.appendingPathComponent(name, isDirectory: true)
            guard Self.isDirectory(source) else { continue }
            var target = state(named: name)
            if fm.fileExists(atPath: target.path) {
                // Taken (a staged lane's state won it): a kept slot, which the mirror sweep
                // collects as it does any kept record.
                let base = name.range(of: Self.keptInfix).map { String(name[..<$0.lowerBound]) } ?? name
                target = keptState(named: base, at: now)
            }
            if let error = Self.move(source, to: target) {
                note(name, failed: "\(relative(source)) (\(error))")
                continue
            }
            Self.settle(target, from: source, role: .mirror)
            note(name, moved: "\(relative(source)) -> \(relative(target))")
        }

        let legacyBackups = root.appendingPathComponent(Self.legacyBackups, isDirectory: true)
        for name in ((try? fm.contentsOfDirectory(atPath: legacyBackups.path)) ?? []).sorted() {
            let source = legacyBackups.appendingPathComponent(name, isDirectory: true)
            guard Self.isDirectory(source) else { continue }
            let target = backups(named: name)
            if !fm.fileExists(atPath: target.path) {
                if let error = Self.move(source, to: target) {
                    note(name, failed: "\(relative(source)) (\(error))")
                } else {
                    note(name, moved: "\(relative(source)) -> \(relative(target))")
                }
                continue
            }
            // Backups there already: each call directory moves on its own (their names are unique).
            var movedCalls = 0
            for call in ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).sorted() {
                let from = source.appendingPathComponent(call, isDirectory: true)
                let to = target.appendingPathComponent(call, isDirectory: true)
                if fm.fileExists(atPath: to.path) {
                    note(name, failed: "\(relative(from)) (\(relative(to)) already exists)")
                } else if let error = Self.move(from, to: to) {
                    note(name, failed: "\(relative(from)) (\(error))")
                } else {
                    movedCalls += 1
                }
            }
            if movedCalls > 0 {
                note(name, moved: "\(movedCalls) backups from \(relative(source)) -> \(relative(target))")
            }
            if (try? fm.contentsOfDirectory(atPath: source.path))?.isEmpty == true {
                try? fm.removeItem(at: source)
            }
        }

        for legacy in [legacyStaged, legacyMirrors, legacyBackups]
        where (try? fm.contentsOfDirectory(atPath: legacy.path))?.isEmpty == true {
            try? fm.removeItem(at: legacy)
        }
        return migrations.keys.sorted().compactMap { migrations[$0] }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// `rename(2)` of `source` to `target`, its parent made first. Nil when it moved, else why.
    private static func move(_ source: URL, to target: URL) -> String? {
        do {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return "\(error.localizedDescription)"
        }
        #if canImport(Darwin)
        let result = Darwin.rename(source.path, target.path)
        #elseif canImport(Musl)
        let result = Musl.rename(source.path, target.path)
        #else
        let result = Glibc.rename(source.path, target.path)
        #endif
        guard result != 0 else { return nil }
        let code = errno
        return "\(String(cString: strerror(code))), errno \(code)"
    }

    /// A state directory moved from `source` to `target`: its role marked, its record's tree path
    /// rewritten when the tree lived inside it (a mirror whose host places no lanes,
    /// `<state>/tree`), and that tree's git link repaired as `git worktree repair` would.
    private static func settle(_ target: URL, from source: URL, role: HydrangeaLaneSessionRole) {
        if Self.role(atState: target) == nil || Self.role(atState: target) == role {
            writeRole(role, atState: target)
        }
        let oldPrefix = source.standardizedFileURL.path
        let newPrefix = target.standardizedFileURL.path
        for file in [mirrorRecordFile, stagingRecordFile] {
            let url = target.appendingPathComponent(file)
            guard let data = try? Data(contentsOf: url),
                var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let treePath = object["treePath"] as? String,
                treePath == oldPrefix || treePath.hasPrefix(oldPrefix + "/")
            else { continue }
            object["treePath"] = newPrefix + treePath.dropFirst(oldPrefix.count)
            if let rewritten = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                try? rewritten.write(to: url, options: .atomic)
            }
        }
        let link = target.appendingPathComponent("tree").appendingPathComponent(".git")
        guard let text = try? String(contentsOf: link, encoding: .utf8),
            let line = text.split(separator: "\n").first, line.hasPrefix("gitdir:")
        else { return }
        let admin = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let back = URL(fileURLWithPath: admin).appendingPathComponent("gitdir")
        guard FileManager.default.fileExists(atPath: back.path) else { return }
        try? Data((link.standardizedFileURL.path + "\n").utf8).write(to: back, options: .atomic)
    }
}

/// One session's former-owner backups under a hold (B9 W4, owner decision 2026-11-08): the
/// uncommitted work this Mac had in a session it ran before it was superseded, which the mirror's
/// first reset backed up before overwriting it. Exempt from pruning until the user acknowledges
/// it (`HydrangeaNode.acknowledgeFormerOwnerBackups`). What the app's owner-backup review lists,
/// one row per session.
public struct HydrangeaFormerOwnerBackup: Sendable, Equatable {
    public var sessionID: SessionID
    /// The session's backups directory (`sessions/<name>/backups`), for Reveal in Finder.
    public var path: String
    /// The held backup directories in it (`<ms>-<opSeq>-<uuid8>`), oldest first.
    public var calls: [String]
    /// The files they hold, and their total size.
    public var pathCount: Int
    public var bytes: Int64
    /// When the hold was placed, and when the newest held backup was taken (nil: none yet, the
    /// mirror's first reset has not run).
    public var since: Date
    public var newestBackupAt: Date?
    public var reason: String
    public var formerOwnerDeviceID: String?

    public init(
        sessionID: SessionID, path: String, calls: [String], pathCount: Int, bytes: Int64,
        since: Date, newestBackupAt: Date?, reason: String, formerOwnerDeviceID: String?
    ) {
        self.sessionID = sessionID
        self.path = path
        self.calls = calls
        self.pathCount = pathCount
        self.bytes = bytes
        self.since = since
        self.newestBackupAt = newestBackupAt
        self.reason = reason
        self.formerOwnerDeviceID = formerOwnerDeviceID
    }
}

extension HydrangeaLaneSessionDirectories {
    /// The reason a returning former owner's hold carries (B9 W4).
    static let formerOwnerReturned = "former-owner-returned"

    /// Every session whose backups a hold covers (`backupHold`), with the backups it holds, by
    /// session directory name. Kept slots hold no backups and are skipped. Reads sizes off the
    /// disk; the held pools are few.
    func heldBackups() -> [HydrangeaFormerOwnerBackup] {
        let fm = FileManager.default
        var found: [HydrangeaFormerOwnerBackup] = []
        for name in ((try? fm.contentsOfDirectory(atPath: sessionsRoot.path)) ?? []).sorted()
        where !Self.isKept(name) {
            guard let hold = backupHold(named: name) else { continue }
            let pool = backups(named: name)
            let calls = ((try? fm.contentsOfDirectory(atPath: pool.path)) ?? []).sorted()
                .filter { $0 != Self.holdFile && hold.holds($0) }
            var files = 0
            var bytes: Int64 = 0
            for call in calls {
                let root = pool.appendingPathComponent(call, isDirectory: true)
                guard let walker = fm.enumerator(atPath: root.path) else { continue }
                while walker.nextObject() != nil {
                    guard walker.fileAttributes?[.type] as? FileAttributeType != .typeDirectory
                    else { continue }
                    files += 1
                    bytes += (walker.fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
                }
            }
            let newest = calls.compactMap { call -> Date? in
                guard let ms = call.split(separator: "-").first.flatMap({ Int64($0) }) else { return nil }
                return Date(timeIntervalSince1970: Double(ms) / 1000)
            }.max()
            found.append(HydrangeaFormerOwnerBackup(
                sessionID: Self.session(atState: state(named: name)), path: pool.path, calls: calls,
                pathCount: files, bytes: bytes, since: hold.since, newestBackupAt: newest,
                reason: hold.reason, formerOwnerDeviceID: hold.formerOwnerDeviceID))
        }
        return found
    }

    /// Deletes the backups `session`'s hold covers, then the hold when nothing it covers is left.
    /// False when no hold was placed or a backup could not be removed (the hold then stays).
    @discardableResult
    func removeHeldBackups(_ session: SessionID) -> Bool {
        let name = Self.name(session)
        guard let hold = backupHold(named: name) else { return false }
        let fm = FileManager.default
        let pool = backups(named: name)
        var removedAll = true
        for call in ((try? fm.contentsOfDirectory(atPath: pool.path)) ?? [])
        where call != Self.holdFile && hold.holds(call) {
            if (try? fm.removeItem(at: pool.appendingPathComponent(call, isDirectory: true))) == nil {
                removedAll = false
            }
        }
        if removedAll { releaseBackups(session) }
        return removedAll
    }
}
