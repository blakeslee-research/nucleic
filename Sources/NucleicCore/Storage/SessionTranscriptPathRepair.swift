import Foundation

/// Rebases session rows stranded by a Chat Storage move onto the registered sessions root.
///
/// Every session row stores an absolute `transcript_path` (`<root>/<id>/transcript.jsonl`, written
/// at creation from the sessions root of that moment) and, for some backends, an absolute native
/// transcript path. Moving Chat Storage (`StorageRelocator`) moves the whole tree and never touches
/// the database, and a restore onto another user name changes the home folder under the same rows,
/// so afterwards the rows name a root that no longer holds the files: the chat does not hydrate, a
/// message to it is dropped, and the integrity scan quarantines it under the old root.
///
/// This planner is pure: it is given the rows, the registered root and a way to ask whether a path
/// exists (injected, so tests need no real tree), and decides per row. A row is rebased onto
/// `<registered root>/<session id>/<same file name>` — exactly the string form session creation
/// uses, and the shape the storage-hardening plan (H2, section 3) will require of every transcript —
/// ONLY when neither the stored transcript file nor the session's archive exists at the stored
/// place, the stored root's volume is present, and the session's storage is at the new place (its
/// directory and that file, or its archive). Everything else is left alone, with the reason carried
/// in the result so the caller can log counts:
/// - the stored file or archive still exists (a leftover copy, a deliberate second root, "both exist");
/// - the stored root lived on a volume that is not mounted now (``mountCollections``);
/// - the stored root differs from the registered one only in case;
/// - the stored path does not have the `<some root>/<session id>/<name>` shape (never invent one);
/// - no storage anywhere (archived away, in flight from another device, or genuinely lost: the
///   integrity scan owns that case);
/// - tombstones (moved to another device) and empty placeholders.
///
/// Paths are compared lexically, as the storage-location code compares roots
/// (`StorageVolumeIdentity.lexicalComparisonPath`): trailing slashes are ignored and a Darwin
/// `/private/{var,tmp,etc}` prefix is folded onto its public alias. Links in stored values are never
/// resolved. Canonically equivalent Unicode spellings compare equal (Swift `==`); a spelling that
/// differs only in case is never rebased, on any volume.
public enum SessionTranscriptPathRepair {
    /// One row to rewrite, with the values it was planned from so the write can compare-and-set.
    public struct Rebase: Sendable, Equatable {
        public let sessionID: SessionID
        /// The `transcript_path` the row held when planned; the write changes nothing if it differs.
        public let storedTranscriptPath: String
        public let transcriptPath: String
        /// The native transcript path the row held when planned (also compared by the write).
        public let storedNativeTranscriptPath: String?
        /// The native path to store: rebased by root prefix, or the stored value unchanged.
        public let nativeTranscriptPath: String?

        init(
            sessionID: SessionID, storedTranscriptPath: String, transcriptPath: String,
            storedNativeTranscriptPath: String?, nativeTranscriptPath: String?
        ) {
            self.sessionID = sessionID
            self.storedTranscriptPath = storedTranscriptPath
            self.transcriptPath = transcriptPath
            self.storedNativeTranscriptPath = storedNativeTranscriptPath
            self.nativeTranscriptPath = nativeTranscriptPath
        }

        var rebasesNativeTranscript: Bool { nativeTranscriptPath != storedNativeTranscriptPath }
    }

    /// Why a row is not rewritten. `underCurrentRoot` is the ordinary case (no file-system access).
    enum Skip: String, Sendable, CaseIterable, Comparable {
        case underCurrentRoot
        case caseVariantOfCurrentRoot
        case storedStorageExists
        case storedVolumeAbsent
        case unrecognisedLayout
        case noStorage
        case tombstone
        case placeholder

        static func < (lhs: Skip, rhs: Skip) -> Bool {
            (allCases.firstIndex(of: lhs) ?? 0) < (allCases.firstIndex(of: rhs) ?? 0)
        }
    }

    enum Decision: Sendable, Equatable {
        case rebase(Rebase)
        case leave(Skip)
    }

    /// The fields of a session row the planner reads: what the store's candidate query
    /// (`SessionMetadataStore.loadSessionTranscriptPathRepairCandidates(outside:)`) returns. Public
    /// only because that public protocol names it; nothing outside this module builds one.
    public struct Row: Sendable, Equatable {
        public let id: SessionID
        public let transcriptPath: String
        public let nativeTranscriptPath: String?
        public let isTombstone: Bool

        init(id: SessionID, transcriptPath: String, nativeTranscriptPath: String?, isTombstone: Bool) {
            self.id = id
            self.transcriptPath = transcriptPath
            self.nativeTranscriptPath = nativeTranscriptPath
            self.isTombstone = isTombstone
        }

        init(_ session: Session) {
            self.init(
                id: session.id, transcriptPath: session.transcriptPath,
                nativeTranscriptPath: session.nativeTranscriptPath,
                isTombstone: session.movedToDeviceID != nil)
        }
    }

    struct Plan: Sendable, Equatable {
        var rebases: [Rebase] = []
        var leftAlone: [Skip: Int] = [:]
        /// True when rows lay outside the registered root but the root itself is absent (an
        /// unmounted drive): nothing was examined row by row.
        var currentRootMissing = false

        var nativeRebased: Int { rebases.filter(\.rebasesNativeTranscript).count }
    }

    /// Directories that hold mount points rather than data. When the nearest EXISTING ancestor of
    /// a stored root is one of these, the stored root lived on a volume that is not mounted now (an
    /// unplugged drive, an absent network share), and its chats must wait for that volume instead
    /// of being repointed at whatever copy the registered root holds (an older one, from a Move
    /// Back whose retire failed). `*` stands for exactly one component: the per-user directory
    /// udisks mounts under (`/media/<user>/<label>`, `/run/media/<user>/<label>`). `/` is here
    /// because the walk always ends there: a missing top-level directory is a mount point too, and
    /// on Windows (`/C:/…`) a drive that does not exist leaves nothing above it but `/`.
    /// A home folder renamed by a restore is NOT matched (its nearest existing ancestor is `/Users`
    /// or `/home`), nor a moved-away default root (`…/Application Support/Nucleic` exists).
    static let mountCollections: [String] = [
        "/", "/Volumes", "/mnt", "/media", "/media/*", "/run/media", "/run/media/*",
    ]

    /// Existence without following a final link: a dangling link at the stored location still
    /// counts as "something is there", so the row is left alone. Same probe as
    /// `SessionStorageArchiver.memberKind(atPath:)` (`attributesOfItem` does not follow the leaf).
    static func entryExists(atPath path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    static func plan(
        _ rows: [Row], sessionsRoot: URL, exists: (String) -> Bool
    ) -> Plan {
        var plan = Plan()
        let rootKey = comparisonKey(sessionsRoot.standardizedFileURL.path)
        var rootPresence: Bool?
        // Rows from one earlier root share its answer: the walk up is done once per stored root.
        var volumeAbsence: [String: Bool] = [:]
        for row in rows {
            // Every row outside the root needs the root: ask once, and only when one shows up.
            let decision = decide(
                row, sessionsRoot: sessionsRoot, rootKey: rootKey,
                rootPresent: {
                    if rootPresence == nil { rootPresence = exists(sessionsRoot.path) }
                    return rootPresence == true
                },
                volumeAbsent: { storedRoot in
                    if let known = volumeAbsence[storedRoot] { return known }
                    let absent = storedVolumeAbsent(root: storedRoot, exists: exists)
                    volumeAbsence[storedRoot] = absent
                    return absent
                },
                exists: exists)
            switch decision {
            case .rebase(let rebase): plan.rebases.append(rebase)
            case .leave(let skip): plan.leftAlone[skip, default: 0] += 1
            }
        }
        plan.currentRootMissing = rootPresence == false
        return plan
    }

    static func decide(
        _ row: Row, sessionsRoot: URL, exists: (String) -> Bool
    ) -> Decision {
        decide(
            row, sessionsRoot: sessionsRoot,
            rootKey: comparisonKey(sessionsRoot.standardizedFileURL.path),
            rootPresent: { exists(sessionsRoot.path) },
            volumeAbsent: { storedVolumeAbsent(root: $0, exists: exists) },
            exists: exists)
    }

    private static func decide(
        _ row: Row, sessionsRoot: URL, rootKey: String, rootPresent: () -> Bool,
        volumeAbsent: (String) -> Bool, exists: (String) -> Bool
    ) -> Decision {
        if row.isTombstone { return .leave(.tombstone) }
        if row.transcriptPath.isEmpty { return .leave(.placeholder) }
        guard let stored = StoredLayout(path: row.transcriptPath, sessionID: row.id.rawValue) else {
            return .leave(.unrecognisedLayout)
        }
        // The fast path: string compares, no file-system access. A spelling of the registered
        // root that differs only in case is never rebased: on a case-insensitive volume it IS the
        // registered root, and on a case-sensitive one guessing which spelling is right is not
        // this repair's call.
        let oldRootKey = comparisonKey(stored.root)
        if oldRootKey == rootKey { return .leave(.underCurrentRoot) }
        if oldRootKey.lowercased() == rootKey.lowercased() { return .leave(.caseVariantOfCurrentRoot) }
        // An absent registered root (an unmounted drive) holds nothing to rebase onto.
        guard rootPresent() else { return .leave(.noStorage) }

        let oldDir = URL(fileURLWithPath: stored.root + "/" + stored.sessionID, isDirectory: true)
        let oldArchive = SessionStorageArchiver.archiveURL(forSessionDir: oldDir).path
        // The stored file or archive (also "both exist") wins: never rewrite a row that may still
        // be right. A bare `<id>` directory does not count: a copy move whose retire failed
        // half-way leaves one behind with the transcript already gone. Short-circuits, so a
        // healthy row elsewhere costs one stat.
        if exists(row.transcriptPath) || exists(oldArchive) {
            return .leave(.storedStorageExists)
        }
        // Nothing there because its volume is not mounted: wait for it, never repoint.
        if volumeAbsent(stored.root) { return .leave(.storedVolumeAbsent) }

        let newDir = sessionsRoot.appendingPathComponent(stored.sessionID, isDirectory: true)
        let newTranscript = newDir.appendingPathComponent(stored.fileName, isDirectory: false)
        let newArchive = SessionStorageArchiver.archiveURL(forSessionDir: newDir)
        guard (exists(newDir.path) && exists(newTranscript.path)) || exists(newArchive.path) else {
            return .leave(.noStorage)
        }

        var native = row.nativeTranscriptPath
        if let storedNative = row.nativeTranscriptPath,
           let rest = relativeRemainder(of: storedNative, underRootKey: oldRootKey)
        {
            let candidate = sessionsRoot.appendingPathComponent(rest, isDirectory: false).path
            if !exists(storedNative), exists(candidate) { native = candidate }
        }
        return .rebase(Rebase(
            sessionID: row.id, storedTranscriptPath: row.transcriptPath,
            transcriptPath: newTranscript.path, storedNativeTranscriptPath: row.nativeTranscriptPath,
            nativeTranscriptPath: native))
    }

    /// Whether `root` (a stored root: absolute, plain components, no trailing slash) lies on a
    /// volume that is not mounted now: it does not exist, and the nearest ancestor that does is a
    /// mount collection (``mountCollections``). `/` is never probed: it always exists.
    static func storedVolumeAbsent(root: String, exists: (String) -> Bool) -> Bool {
        var path = root
        var isStoredRoot = true
        while path != "/", !path.isEmpty {
            if exists(path) { return !isStoredRoot && isMountCollection(path) }
            isStoredRoot = false
            guard let slash = path.lastIndex(of: "/") else { return true }
            path = slash == path.startIndex ? "/" : String(path[..<slash])
        }
        return true
    }

    private static func isMountCollection(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        return mountCollections.contains { pattern in
            let parts = pattern.split(separator: "/")
            return parts.count == components.count
                && zip(parts, components).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }

    /// `<root>/<session id>/<file name>`, read lexically from a stored value. Refuses anything
    /// else: a relative path, empty, `.` or `..` components, a trailing slash, a directory not
    /// named by the session's id, or a root that is the file-system root.
    private struct StoredLayout {
        let root: String
        let sessionID: String
        let fileName: String

        init?(path: String, sessionID: String) {
            guard path.hasPrefix("/") else { return nil }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            // ["", <root components…>, <id>, <name>], with at least one root component.
            guard components.count >= 4 else { return nil }
            let tail = components.dropFirst()
            guard tail.allSatisfy(SessionTranscriptPathRepair.isPlainComponent) else { return nil }
            guard components[components.count - 2] == Substring(sessionID) else { return nil }
            self.root = components.dropLast(2).joined(separator: "/")
            self.sessionID = sessionID
            self.fileName = String(components[components.count - 1])
        }
    }

    private static func isPlainComponent(_ component: Substring) -> Bool {
        !component.isEmpty && component != "." && component != ".."
    }

    /// The part of `path` below the root whose comparison key is `rootKey`, or nil when `path`
    /// is not lexically under it. Works for any home layout under the root — the chat's own
    /// `<root>/<id>/claude-home/…` and the planned `<root>/.control-homes/<id>/…` alike — because
    /// only the root prefix changes.
    private static func relativeRemainder(of path: String, underRootKey rootKey: String) -> String? {
        let key = comparisonKey(path)
        guard key.hasPrefix(rootKey + "/") else { return nil }
        let rest = key.dropFirst(rootKey.count + 1)
        let components = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy(isPlainComponent) else { return nil }
        return String(rest)
    }

    private static let privateAliases = ["/private/var", "/private/tmp", "/private/etc"]

    /// The lexical form two paths are compared in: no trailing slash, and Darwin's
    /// `/private/{var,tmp,etc}` folded onto `/{var,tmp,etc}`. Never touches the file system.
    static func comparisonKey(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        for alias in privateAliases where path == alias || path.hasPrefix(alias + "/") {
            path.removeFirst("/private".count)
            break
        }
        return path
    }

    /// The byte-exact prefix ranges of the registered root, for the store's candidate query: one
    /// `(lower, upper)` pair per spelling a row under the root may be stored with — the lexical
    /// form, and its Darwin `/private` twin when it has one. A path is under the spelling `P`
    /// exactly when `P + "/" < path < P + "0"` in byte order (`"0"` is the byte after `"/"`), which
    /// is case-sensitive, unlike SQL `LIKE`. Empty for the file-system root (every row is then a
    /// candidate, and the planner refuses that layout anyway).
    static func candidateExclusionRanges(for sessionsRoot: URL) -> [(lower: String, upper: String)] {
        let key = comparisonKey(sessionsRoot.standardizedFileURL.path)
        guard key != "/", key.hasPrefix("/") else { return [] }
        var spellings = [key]
        let hasPrivateTwin = privateAliases.contains { alias in
            let publicAlias = String(alias.dropFirst("/private".count))
            return key == publicAlias || key.hasPrefix(publicAlias + "/")
        }
        if hasPrivateTwin { spellings.append("/private" + key) }
        return spellings.map { (lower: $0 + "/", upper: $0 + "0") }
    }
}
