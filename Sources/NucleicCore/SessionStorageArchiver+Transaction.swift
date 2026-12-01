import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Compress and extract as one storage transaction (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`
/// D1, D2): every on-disk state a crash, a kill or a failed syscall can leave behind holds exactly
/// one authoritative complete copy of the session, no step discards a copy unless the other is
/// proven equivalent, and when that proof is impossible both are kept.
///
/// Every name one session's storage can take lives beside it under `sessions/`, dot-prefixed
/// except the two live ones:
///
/// | name | meaning |
/// |---|---|
/// | `<id>/`, `<id>.tar.gz` | the live directory and archive |
/// | `.<id>.tar.gz.partial` | an archive being written; never authoritative |
/// | `.<id>.verify/` | the verification extraction of a partial or an archive |
/// | `.<id>.unpack/` | a staged extraction holding `<id>/` until it is published |
/// | `.<id>.retired` | a complete directory renamed away once its archive was published (the compress commit point) |
/// | `.<id>.deleting` | a retired directory whose delete started |
/// | `.<id>.quarantine-<UTC>/` | a copy reconcile could not prove redundant, with `reason.json` |
/// | `.<id>.slim/`, `.<id>.read/`, `.<id>.restore/`, `.<id>.members` | slim / staged-read staging and the tar member list |
///
/// ``reconcileLocked(_:scope:)`` runs at the start of every public entry point (and once per
/// session from the launch scan) and settles whatever an interrupted transaction left, by the
/// rule table on ``ReconcileRule``. While archive mutations are off
/// (``SessionStorageSettings``) it only classifies and logs.
extension SessionStorageArchiver {

    // MARK: - Names

    struct TransactionNames: Sendable {
        let id: String
        let root: URL

        init(sessionDir dir: URL) {
            id = dir.lastPathComponent
            root = dir.deletingLastPathComponent()
        }

        var dir: URL { root.appendingPathComponent(id, isDirectory: true) }
        var archive: URL { SessionStorageArchiver.archiveURL(forSessionDir: dir) }
        /// LEGACY root names (`partial`, `verify`, `unpack`, `memberList`, `read`, `restore`):
        /// where builds before the private work directory kept their scratch. Nothing writes
        /// them any more (the scratch lives in a ``SessionStorageWorkDirectory`` operation, the
        /// `in:` names below); with archive mutations on, reconcile still deletes (path-based
        /// `deleteTree`) or quarantines whatever it finds at one of them, so an entry planted
        /// there is still acted on (left open for H2).
        var partial: URL { hidden("tar.gz.partial", directory: false) }
        var verify: URL { hidden("verify") }
        var unpack: URL { hidden("unpack") }
        var retired: URL { hidden("retired") }
        var deleting: URL { hidden("deleting") }
        var slim: URL { hidden("slim") }
        var memberList: URL { hidden("members", directory: false) }
        /// Containment's staged-read directories (``withStagedSession(sessionDir:members:_:)``,
        /// ``restoreForHydration(sessionDir:)``), legacy root names (see above).
        var read: URL { hidden("read") }
        var restore: URL { hidden("restore") }

        func quarantine(stamp: String) -> URL { hidden("quarantine-\(stamp)") }

        private func hidden(_ suffix: String, directory: Bool = true) -> URL {
            root.appendingPathComponent(".\(id).\(suffix)", isDirectory: directory)
        }

        // Scratch names inside one work-directory operation directory (`operation`, from
        // `SessionStorageWorkDirectory.beginOperation`). In the default placement (beside the
        // sessions root) no container the app starts mounts it, so nothing but this user's own
        // processes can plant a link, a FIFO or a directory at these names; that is not enforced
        // until H2's mount guard. There is no placement inside the root: where the sibling cannot
        // be used, operations are refused (`ArchiveError.workDirectoryUnavailable`).

        /// The work directory beside the sessions root (nil for an unusable root name); see
        /// `SessionStorageWorkDirectory.placement` for when it is unavailable.
        var workDirectory: URL? { SessionStorageWorkDirectory.url(forSessionsRoot: root) }
        /// The archive being written; renamed to ``archive`` once verified.
        func partial(in operation: URL) -> URL {
            operation.appendingPathComponent("\(id).tar.gz.partial", isDirectory: false)
        }
        /// tar's NUL-separated `-T` member list.
        func memberList(in operation: URL) -> URL {
            operation.appendingPathComponent("members", isDirectory: false)
        }
        /// The verification extraction of a partial or an archive.
        func verify(in operation: URL) -> URL {
            operation.appendingPathComponent("verify", isDirectory: true)
        }
        /// A transactional unpack's staging root, holding `<id>/` until it is renamed to ``dir``.
        func unpack(in operation: URL) -> URL {
            operation.appendingPathComponent(SessionStorageWorkDirectory.unpackName, isDirectory: true)
        }
        /// A staged read's or restore's staging root (`label` is `read` or `restore`), named
        /// `.<id>.<label>` as before so the staged `<id>/` sits in a directory of the same name.
        func staging(_ label: String, in operation: URL) -> URL {
            operation.appendingPathComponent(".\(id).\(label)", isDirectory: true)
        }

        /// The dot-prefixed suffixes above that reconcile owns (quarantine directories excluded:
        /// nothing ever deletes those).
        static let transientSuffixes = [
            ".tar.gz.partial", ".verify", ".unpack", ".retired", ".deleting", ".slim", ".members",
            ".read", ".restore",
        ]
    }

    /// The session id a `sessions/` entry belongs to, or nil for anything reconcile does not own
    /// (quarantine directories, markers, the quarantine index, the integrity-scan cache).
    static func sessionID(forStorageEntry name: String) -> String? {
        let candidate: String
        if name.hasPrefix(".") {
            guard let suffix = TransactionNames.transientSuffixes.first(where: { name.hasSuffix($0) })
            else { return nil }
            candidate = String(name.dropFirst().dropLast(suffix.count))
        } else if name.hasSuffix(".tar.gz") {
            candidate = String(name.dropLast(".tar.gz".count))
        } else {
            candidate = name
        }
        return UUID(uuidString: candidate) == nil ? nil : candidate
    }

    // MARK: - Seams

    /// Where a transaction can be observed or made to fail. Tests snapshot the sessions root at
    /// each point (crash matrix) or throw an errno from it (error matrix).
    enum FaultPoint: Sendable, Hashable, CustomStringConvertible {
        /// Between the member walk and `tar -c` (a member can vanish here).
        case afterMemberWalk
        case afterPartialWrite
        case afterVerify
        case afterPublishArchive
        case afterRetireRename
        /// Before the delete walker removes its `n`th entry of `.<id>.deleting`.
        case deletingEntry(Int)
        case afterStageExtract
        case afterStagedValidate
        case afterPublishDir
        case beforeConsumeArchive
        /// Before reconcile applies `rule`.
        case reconcile(ReconcileRule)
        /// The member walk reached this session-relative path; a throw here is recorded as an
        /// unreadable entry (``ArchiveError/incompleteEnumeration(_:)``).
        case walkEntry(String)
        /// A staged extraction's tar is running with this pid (a test can SIGKILL it).
        case tarStarted(pid: Int32)

        var description: String {
            switch self {
            case .afterMemberWalk: return "afterMemberWalk"
            case .afterPartialWrite: return "afterPartialWrite"
            case .afterVerify: return "afterVerify"
            case .afterPublishArchive: return "afterPublishArchive"
            case .afterRetireRename: return "afterRetireRename"
            case .deletingEntry(let n): return "deletingEntry(\(n))"
            case .afterStageExtract: return "afterStageExtract"
            case .afterStagedValidate: return "afterStagedValidate"
            case .afterPublishDir: return "afterPublishDir"
            case .beforeConsumeArchive: return "beforeConsumeArchive"
            case .reconcile(let rule): return "reconcile(\(rule.rawValue))"
            case .walkEntry(let path): return "walkEntry(\(path))"
            case .tarStarted: return "tarStarted"
            }
        }
    }

    typealias FaultHook = @Sendable (FaultPoint) throws -> Void

    /// The fault seam. Task-local rather than a process-wide static so a test's hook only fires
    /// for the archiver calls that test makes, while other suites run concurrently.
    @TaskLocal static var faultHook: FaultHook?

    /// Pins the archive-mutation switch for the current task (tests); nil reads
    /// ``SessionStorageSettings/archiveMutationsEnabled(in:)``.
    @TaskLocal static var mutationsOverride: Bool?

    /// Replaces the system tar for the current task (tests: a tar that drops a member).
    @TaskLocal static var tarExecutableOverride: URL?

    static func fault(_ point: FaultPoint) throws {
        try faultHook?(point)
    }

    static func archiveMutationsEnabled() -> Bool {
        mutationsOverride ?? SessionStorageSettings.archiveMutationsEnabled()
    }

    // MARK: - Reconcile

    /// Reconcile's rule table, applied in this order. "Authoritative copy" means the live
    /// directory or the live archive.
    enum ReconcileRule: String, Sendable, Hashable, CaseIterable, Codable {
        /// `.deleting` + archive: the retire committed; finish the delete.
        case finishDeleting
        /// `.deleting`, no archive: never delete the only copy — quarantine it.
        case quarantineDeleting
        /// `.retired` + archive: advance to `.deleting` and delete.
        case finishRetired
        /// `.retired` + directory: two directories — quarantine the retired one.
        case quarantineRetired
        /// `.retired`, no archive, no directory: rename it back to `<id>/`.
        case restoreRetired
        /// `.partial` beside an authoritative copy: delete.
        case removePartial
        /// `.verify` beside an authoritative copy: delete.
        case removeVerify
        /// `.unpack` beside the archive (or empty): delete.
        case removeUnpack
        /// `.slim` / `.read` / `.restore` / `.members` beside an authoritative copy: delete.
        case removeStagingCopy
        /// A transient copy with no authoritative copy beside it (or a populated `.unpack` beside
        /// a directory but no archive): quarantine it, never delete.
        case quarantineOrphanCopy
        /// Directory + archive, equal member for member: finish the retire.
        case retireDirEqualToArchive
        /// Directory + archive, the directory a strict subset whose missing members are only
        /// Codex runtime prune paths or archive exclusions: the archive wins, retire the directory.
        case retireDirInsideArchive
        /// Directory + archive, the directory a strict subset missing other members: the archive
        /// wins, the directory goes to quarantine.
        case quarantineDirInsideArchive
        /// Directory + archive otherwise (newer writes, an unreadable archive): the directory wins,
        /// the archive goes to quarantine.
        case quarantineArchiveBesideDir
        /// Directory + archive that cannot be compared (the directory cannot be walked
        /// completely, no tar): both stay, the directory wins for reads, and it is recorded.
        case keepBothUnverifiable
    }

    enum ReconcileScope: Sendable, Equatable {
        /// Everything in the rule table. Maintenance entry points and the launch scan for
        /// sessions nothing is reading.
        case full
        /// Leftovers only; a directory beside an archive is left alone (the directory wins for
        /// reads). Read entry points, which may run beside a live writer.
        case leftovers
        /// Classify and log; rename or delete nothing.
        case reportOnly
    }

    struct ReconcileReport: Sendable, Equatable {
        enum State: Sendable, Equatable { case neither, directoryOnly, archiveOnly, both }

        var state: State = .neither
        /// Rules applied (in order).
        var applied: [ReconcileRule] = []
        /// Rules that matched but were not applied: report-only mode, or the rule's action failed.
        var pending: [ReconcileRule] = []
        var failures: [String] = []
        var quarantined: [URL] = []

        var isClean: Bool { applied.isEmpty && pending.isEmpty && failures.isEmpty }
    }

    /// ``reconcileLocked(_:scope:)`` under the session's lock.
    @discardableResult
    static func reconcile(sessionDir dir: URL, scope: ReconcileScope = .full) -> ReconcileReport {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }
        return reconcileLocked(TransactionNames(sessionDir: dir), scope: scope)
    }

    /// Settle whatever an interrupted transaction left for this session. The caller holds the
    /// session's lock. Runs report-only while archive mutations are off or the data root is
    /// read-only, whatever `scope` asks for.
    @discardableResult
    static func reconcileLocked(_ names: TransactionNames, scope requested: ReconcileScope)
        -> ReconcileReport
    {
        let readOnlyRoot = DataRootFormatVersion.verdict(forSessionDirectory: names.dir).isReadOnly
        let scope: ReconcileScope =
            archiveMutationsEnabled() && !readOnlyRoot ? requested : .reportOnly
        let act = scope != .reportOnly
        let fm = FileManager.default
        func exists(_ url: URL) -> Bool { memberKind(atPath: url.path) != nil }
        var report = ReconcileReport()

        func apply(_ rule: ReconcileRule, _ body: () throws -> Void) {
            guard act else {
                report.pending.append(rule)
                return
            }
            do {
                try fault(.reconcile(rule))
                try body()
                report.applied.append(rule)
            } catch {
                report.pending.append(rule)
                report.failures.append("\(rule.rawValue): \(error)")
            }
        }
        func quarantine(_ item: URL, _ rule: ReconcileRule, _ reason: String) throws {
            report.quarantined.append(
                try quarantineLocked(item, names: names, rule: rule, reason: reason))
        }

        // A. Retired and deleting directories.
        if exists(names.deleting) {
            if exists(names.archive) {
                apply(.finishDeleting) { try deleteTree(names.deleting, faults: true) }
            } else {
                apply(.quarantineDeleting) {
                    try quarantine(names.deleting, .quarantineDeleting,
                        "a directory whose delete had started, with no archive beside it")
                }
            }
        }
        if exists(names.retired) {
            if exists(names.archive) {
                apply(.finishRetired) { try finishRetireLocked(names) }
            } else if exists(names.dir) {
                apply(.quarantineRetired) {
                    try quarantine(names.retired, .quarantineRetired,
                        "a retired directory beside a live directory and no archive")
                }
            } else {
                apply(.restoreRetired) { try renameDurably(names.retired, to: names.dir) }
            }
        }

        // B. Transient copies: deleted only while an authoritative copy exists beside them.
        let copies: [(URL, ReconcileRule)] = [
            (names.partial, .removePartial), (names.verify, .removeVerify),
            (names.unpack, .removeUnpack), (names.slim, .removeStagingCopy),
            (names.read, .removeStagingCopy), (names.restore, .removeStagingCopy),
            (names.memberList, .removeStagingCopy),
        ]
        for (copy, rule) in copies where exists(copy) {
            let hasArchive = exists(names.archive)
            let deletable: Bool
            if copy == names.unpack {
                // A populated staging extraction is the only copy once a consuming unpack
                // unlinked the archive, and an independent copy beside a directory it was not
                // published as — either way, never deleted without the archive.
                let staged = copy.appendingPathComponent(names.id, isDirectory: true)
                deletable = hasArchive || !exists(staged)
            } else if copy == names.memberList {
                deletable = true  // a list of names, never data
            } else {
                deletable = hasArchive || exists(names.dir)
            }
            if deletable {
                apply(rule) { try deleteTree(copy, faults: false) }
            } else {
                apply(.quarantineOrphanCopy) {
                    try quarantine(copy, .quarantineOrphanCopy,
                        "\(copy.lastPathComponent) with no authoritative copy beside it")
                }
            }
        }

        // C. Directory beside archive: only a full reconcile compares them.
        if scope == .full, exists(names.dir), exists(names.archive) {
            let verdict: DirectoryArchiveVerdict?
            do {
                verdict = try compareDirectoryWithArchive(names)
            } catch let error as ArchiveError {
                switch error {
                case .workDirectoryUnavailable:
                    // The root cannot be archived now (logged once per root and reason by the
                    // work directory): skip the comparison and change nothing, so no record keeps
                    // the session out of maintenance once the root is usable again.
                    verdict = nil
                case .incompleteEnumeration, .unsupportedMember, .tarNotFound, .missingDirectory:
                    verdict = .unverifiable("\(error.localizedDescription)")
                default:
                    verdict = .differs("the archive cannot be read: \(error.localizedDescription)")
                }
            } catch {
                verdict = .unverifiable("\(error)")
            }
            switch verdict {
            case .equal:
                apply(.retireDirEqualToArchive) { try retireLocked(names) }
            case .dirInsideArchive(let missing, let regenerableOnly):
                if regenerableOnly {
                    apply(.retireDirInsideArchive) { try retireLocked(names) }
                } else {
                    apply(.quarantineDirInsideArchive) {
                        try quarantine(names.dir, .quarantineDirInsideArchive,
                            "the directory lacks archive members: "
                                + missing.sorted().prefix(20).joined(separator: ", "))
                    }
                }
            case .differs(let detail):
                apply(.quarantineArchiveBesideDir) {
                    try quarantine(names.archive, .quarantineArchiveBesideDir,
                        "the directory differs from the archive (the directory wins): \(detail)")
                }
            case .unverifiable(let detail):
                apply(.keepBothUnverifiable) {
                    try recordQuarantine(names, rule: .keepBothUnverifiable, detail: detail, moved: nil)
                }
            case nil:
                break
            }
        }

        let hasDir = fm.fileExists(atPath: names.dir.path)
        let hasArchive = fm.fileExists(atPath: names.archive.path)
        switch (hasDir, hasArchive) {
        case (true, true): report.state = .both
        case (true, false): report.state = .directoryOnly
        case (false, true): report.state = .archiveOnly
        case (false, false): report.state = .neither
        }
        logFindings(report, names: names, act: act)
        return report
    }

    /// Reconcile every session found under `root` once, each under its own lock (the launch
    /// scan). `scopes` picks a session's scope by id; ids it does not name get `fallback`.
    static func reconcileSessionsRoot(
        _ root: URL, scopes: [String: ReconcileScope], fallback: ReconcileScope
    ) -> [String: ReconcileReport] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var ids = Set<String>()
        for entry in entries {
            guard let id = sessionID(forStorageEntry: entry) else { continue }
            // A bare `<id>` counts only as a directory.
            if entry == id, memberKind(atPath: root.appendingPathComponent(entry).path) != .directory {
                continue
            }
            ids.insert(id)
        }
        var reports: [String: ReconcileReport] = [:]
        for id in ids.sorted() {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            let lock = lock(for: dir)
            lock.lock()
            reports[id] = reconcileLocked(TransactionNames(sessionDir: dir), scope: scopes[id] ?? fallback)
            lock.unlock()
        }
        return reports
    }

    // MARK: - Directory ⇄ archive comparison

    enum DirectoryArchiveVerdict: Sendable, Equatable {
        case equal
        case dirInsideArchive(missing: Set<String>, regenerableOnly: Bool)
        case differs(String)
        case unverifiable(String)
    }

    /// Compare the live directory with the archive member for member (type, size, SHA-256, link
    /// target): the archive is extracted into `.<id>.verify/`, checked against its own listing,
    /// and walked. Directory paths the archive never holds (``archiveHomeExclusions``) are not
    /// counted as directory-only extras.
    static func compareDirectoryWithArchive(_ names: TransactionNames) throws -> DirectoryArchiveVerdict {
        let directory = try archiveMemberList(of: names.dir, applyingExclusions: false)
        // The verification extraction goes into a private work-directory operation, never
        // `.<id>.verify/` in the sessions root. An unusable work directory throws: reconcile
        // records `missingDirectory` as unverifiable (both copies kept) and skips the comparison
        // on `workDirectoryUnavailable` (nothing recorded, nothing changed).
        let operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: names.root)
        defer { SessionStorageWorkDirectory.endOperation(operation) }
        let archived = try manifestOfArchive(
            names.archive, verifyRoot: names.verify(in: operation), sessionName: names.id)
        var missing = Set<String>()
        for (name, member) in archived.members {
            guard let mine = directory.members[name] else {
                missing.insert(name)
                continue
            }
            if mine != member { return .differs("\(name) differs") }
        }
        let extras = directory.members.keys.filter {
            archived.members[$0] == nil && !isExcludedArchiveMember($0, sessionName: names.id)
        }
        if let extra = extras.min() { return .differs("\(extra) exists only in the directory") }
        if missing.isEmpty { return .equal }
        let regenerableOnly = missing.allSatisfy {
            isExcludedArchiveMember($0, sessionName: names.id)
                || isCodexRuntimePruneMember($0, sessionName: names.id)
        }
        return .dirInsideArchive(missing: missing, regenerableOnly: regenerableOnly)
    }

    /// Whether an archive member is (under) one of ``codexRuntimePrunePaths``.
    static func isCodexRuntimePruneMember(_ member: String, sessionName: String) -> Bool {
        let prefix = sessionName + "/claude-home/.codex/"
        guard member.hasPrefix(prefix) else { return false }
        let relative = String(member.dropFirst(prefix.count))
        return codexRuntimePrunePaths.contains { relative == $0 || relative.hasPrefix($0 + "/") }
    }

    /// Extract `archive` into a fresh `verifyRoot`, require the extracted tree to hold exactly the
    /// listed members, and return its manifest. `verifyRoot` is always removed.
    ///
    /// The extraction is wherever the CALLER puts `verifyRoot`: the archiver's own callers pass a
    /// directory inside a private work-directory operation (`TransactionNames.verify(in:)`), never
    /// a name in the sessions root; tests pass their own scratch directory. The archive goes
    /// through ``extractJudgedArchive(_:into:sessionName:members:extract:)``: opened once
    /// (no-follow, non-blocking, regular files only), its listing judged before tar writes
    /// anything, and listed and extracted from that one descriptor.
    static func manifestOfArchive(_ archive: URL, verifyRoot: URL, sessionName: String) throws -> MemberManifest {
        let fm = FileManager.default
        removeCopy(verifyRoot)
        defer { removeCopy(verifyRoot) }
        try fm.createDirectory(at: verifyRoot, withIntermediateDirectories: false)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: verifyRoot.path)
        let judged = try extractJudgedArchive(
            archive, into: verifyRoot, sessionName: sessionName, members: [], extract: nil)
        let listed = try normalizedNames(judged.listing)
        let extracted = verifyRoot.appendingPathComponent(sessionName, isDirectory: true)
        let manifest = try archiveMemberList(of: extracted, applyingExclusions: false)
        guard manifest.names == listed else {
            throw ArchiveError.verificationMismatch(describeDifference(listed: listed, found: manifest.names))
        }
        return manifest
    }

    static func describeDifference(listed: Set<String>, found: Set<String>) -> String {
        let absent = listed.subtracting(found).sorted().prefix(5)
        let unlisted = found.subtracting(listed).sorted().prefix(5)
        var parts: [String] = []
        if !absent.isEmpty { parts.append("listed but absent: " + absent.joined(separator: ", ")) }
        if !unlisted.isEmpty { parts.append("present but unlisted: " + unlisted.joined(separator: ", ")) }
        return parts.joined(separator: "; ")
    }

    // MARK: - Retire and delete

    /// The compress commit point and what follows it: rename the directory to `.<id>.retired`
    /// (durably), then advance to `.<id>.deleting` and delete it with ``deleteTree(_:faults:)``.
    /// The caller must already have proven the archive authoritative.
    static func retireLocked(_ names: TransactionNames) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: names.retired.path), !fm.fileExists(atPath: names.deleting.path)
        else {
            throw ArchiveError.verificationMismatch(
                "a retired or deleting directory for \(names.id) already exists")
        }
        try renameDurably(names.dir, to: names.retired)
        try fault(.afterRetireRename)
        try finishRetireLocked(names)
    }

    /// `.<id>.retired` → `.<id>.deleting` → gone.
    static func finishRetireLocked(_ names: TransactionNames) throws {
        if FileManager.default.fileExists(atPath: names.deleting.path) {
            try deleteTree(names.deleting, faults: true)
        }
        try renameDurably(names.retired, to: names.deleting)
        try deleteTree(names.deleting, faults: true)
    }

    /// Delete `url` and everything under it without following symlinks, children first. With
    /// `faults`, ``FaultPoint/deletingEntry(_:)`` fires before each removal (the `.deleting` walk;
    /// copies are removed without it). Directories without owner write/search permission (Go's
    /// read-only module cache, say) are opened up first. A missing `url` is not an error.
    ///
    /// Path-based, so "without following" holds only for an entry that does not change while it
    /// runs: a directory swapped for a link between its type check and its listing is recursed
    /// through, and the permission repair (`chmod` by path) follows a link swapped in at the
    /// final component. Left open for H2 for the names in the sessions root; the work
    /// directory's own removal (`SessionStorageWorkDirectory.removeContents`) is descriptor-based.
    static func deleteTree(_ url: URL, faults: Bool) throws {
        var counter = 0
        try deleteEntry(url.path, faults: faults, counter: &counter)
    }

    private static func deleteEntry(_ path: String, faults: Bool, counter: inout Int) throws {
        let fm = FileManager.default
        guard let kind = memberKind(atPath: path) else { return }
        if kind == .directory {
            if let mode = (try? fm.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber,
               mode.intValue & 0o700 != 0o700
            {
                try? fm.setAttributes([.posixPermissions: mode.intValue | 0o700], ofItemAtPath: path)
            }
            for child in try fm.contentsOfDirectory(atPath: path).sorted() {
                try deleteEntry(path + "/" + child, faults: faults, counter: &counter)
            }
        }
        if faults { try fault(.deletingEntry(counter)) }
        counter += 1
        #if os(Windows)
        try fm.removeItem(atPath: path)
        #else
        let status = kind == .directory ? rmdir(path) : unlink(path)
        guard status == 0 else { throw posixFailure(errno, path) }
        #endif
    }

    /// Best-effort removal of a staging copy (never authoritative data).
    static func removeCopy(_ url: URL) {
        try? deleteTree(url, faults: false)
    }

    // MARK: - Quarantine

    /// Move `item` into a fresh `.<id>.quarantine-<UTC>/` beside it, with `reason.json`, and
    /// record the session in the quarantine index so automatic maintenance leaves it alone.
    /// Ordered so a crash at any step leaves `item` either where it was or inside the quarantine.
    static func quarantineLocked(
        _ item: URL, names: TransactionNames, rule: ReconcileRule, reason: String
    ) throws -> URL {
        let fm = FileManager.default
        let detectedAt = Date()
        let stamp = quarantineStamp(detectedAt)
        var target = names.quarantine(stamp: stamp)
        var suffix = 2
        while fm.fileExists(atPath: target.path) {
            target = names.quarantine(stamp: "\(stamp)-\(suffix)")
            suffix += 1
        }
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let reasonFile = QuarantineReason(
            sessionID: names.id, rule: rule.rawValue, reason: reason,
            item: item.lastPathComponent, detectedAt: detectedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(reasonFile).write(
            to: target.appendingPathComponent("reason.json"), options: .atomic)
        let moved = target.appendingPathComponent(item.lastPathComponent)
        try recordQuarantine(names, rule: rule, detail: reason, moved: moved)
        try renameDurably(item, to: moved)
        return target
    }

    static func recordQuarantine(
        _ names: TransactionNames, rule: ReconcileRule, detail: String, moved: URL?
    ) throws {
        try SessionStorageQuarantineIndex.add(
            SessionStorageQuarantineRecord(
                sessionID: names.id, reason: "reconcile:\(rule.rawValue)", detail: detail,
                quarantinedPaths: moved.map { [$0.path] }, detectedAt: Date()),
            sessionsRoot: names.root)
    }

    /// Whether automatic maintenance must leave this session's storage alone.
    static func isQuarantined(_ names: TransactionNames) -> Bool {
        SessionStorageQuarantineIndex.contains(sessionID: names.id, sessionsRoot: names.root)
    }

    struct QuarantineReason: Codable, Sendable {
        let sessionID: String
        let rule: String
        let reason: String
        let item: String
        let detectedAt: Date
    }

    static func quarantineStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    // MARK: - Logging

    private static let findingsLock = NSLock()
    nonisolated(unsafe) private static var loggedFindings: Set<String> = []

    /// One line per (session, rule set) per process: a leftover a read keeps meeting while the
    /// switch is off is reported once, not on every read.
    private static func logFindings(_ report: ReconcileReport, names: TransactionNames, act: Bool) {
        guard !report.isClean else { return }
        let applied = report.applied.map(\.rawValue).joined(separator: ",")
        let pending = report.pending.map(\.rawValue).joined(separator: ",")
        let key = "\(names.root.path)/\(names.id)|\(applied)|\(pending)|\(act)"
        findingsLock.lock()
        let fresh = loggedFindings.insert(key).inserted
        findingsLock.unlock()
        guard fresh || !report.applied.isEmpty else { return }
        var line = "Session storage reconcile \(names.id):"
        if !report.applied.isEmpty { line += " applied [\(applied)]" }
        if !report.pending.isEmpty {
            line += act ? " failed [\(pending)]" : " would apply [\(pending)] (report-only)"
        }
        if !report.failures.isEmpty { line += " — " + report.failures.joined(separator: "; ") }
        if !report.quarantined.isEmpty {
            line += " quarantined " + report.quarantined.map(\.lastPathComponent).joined(separator: ", ")
        }
        NSLog("%@", line)
    }

    // MARK: - Durable file primitives

    /// `rename(2)` then fsync the destination's parent (and the source's, if different).
    /// `replacing` allows an existing regular-file destination to be replaced atomically.
    static func renameDurably(_ source: URL, to destination: URL, replacing: Bool = false) throws {
        #if os(Windows)
        if replacing, FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
        #else
        guard rename(source.path, destination.path) == 0 else {
            throw posixFailure(errno, destination.path)
        }
        let parent = destination.deletingLastPathComponent()
        try syncPath(parent)
        let sourceParent = source.deletingLastPathComponent()
        if sourceParent.standardizedFileURL.path != parent.standardizedFileURL.path {
            try syncPath(sourceParent)
        }
        #endif
    }

    /// fsync one file or directory, checked.
    static func syncPath(_ url: URL) throws {
        #if !os(Windows)
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw posixFailure(errno, url.path) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posixFailure(errno, url.path) }
        #endif
    }

    /// fsync every regular file and directory under (and including) `root`, children first.
    static func syncTree(_ root: URL) throws {
        guard let kind = memberKind(atPath: root.path) else { return }
        if kind == .directory {
            for child in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                try syncTree(root.appendingPathComponent(child))
            }
        }
        if kind != .symlink { try syncPath(root) }
    }

    static func posixFailure(_ code: Int32, _ path: String) -> Error {
        CocoaError(.fileWriteUnknown, userInfo: [
            NSFilePathErrorKey: path,
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
        ])
    }

    /// The type of the entry at `path` itself (symlinks are not followed), or nil when absent.
    static func memberKind(atPath path: String) -> MemberManifest.Kind? {
        guard let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type]
            as? FileAttributeType
        else { return nil }
        switch type {
        case .typeDirectory: return .directory
        case .typeRegular: return .regular
        case .typeSymbolicLink: return .symlink
        default: return .other
        }
    }
}
