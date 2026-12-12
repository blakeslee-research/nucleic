import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

/// Relocates a project's repository tree to a new filesystem location while keeping
/// git's linked worktrees and Nucleic's stored paths intact — the "safe move" used to
/// pull a project out of iCloud, where sync conflicts and undownloaded placeholder
/// stubs (`*.icloud`) silently corrupt the working copy.
///
/// Pure path math is `static` + unit-testable; the filesystem/iCloud/git steps are
/// instance methods over `GitRunner` + `FileManager`. Orchestration (stopping sessions,
/// rewriting the metadata DB, and the copy → verify → delete-source ordering) lives in
/// `AppStore.moveProject`, which calls these in sequence and only deletes the source
/// once the new copy verifies.
public struct ProjectRelocator: Sendable {
    private let git: GitRunner
    /// Optional Smart Move diagnostics sink. When present, the iCloud-prep / copy / repair steps
    /// trace what they find and do; nil (the default) keeps everything silent. See `MoveLog`.
    private let log: MoveLog?

    public init(git: GitRunner = GitRunner(), log: MoveLog? = nil) {
        self.git = git
        self.log = log
    }

    // MARK: - Path math (pure)

    /// Prefix-swap `path` from under `oldRoot` to `newRoot`, comparing canonical
    /// (symlink-resolved) forms. Returns `newRoot` when `path` *is* the root, and the
    /// original `path` unchanged when it isn't under `oldRoot` at all — e.g. a custom
    /// `worktreeBase` or a git worktree living outside the moved tree, which doesn't move.
    public static func rewrite(path: String, oldRoot: String, newRoot: String) -> String {
        let canonOld = GitWorktreeManager.canonical(oldRoot)
        let canonPath = GitWorktreeManager.canonical(path)
        // By bytes (round 6d, review 10): a `Character` prefix test said a worktree whose first folder below the root
        // starts with a combining mark was outside the moved tree, so its record kept pointing at the old place; and
        // `==` took another Unicode spelling of the root for the root.
        guard let below = HostPathBytes.components(of: canonPath, below: canonOld) else { return path }
        if below.isEmpty { return newRoot }
        return (newRoot as NSString).appendingPathComponent(below.joined(separator: "/"))
    }

    // MARK: - iCloud preparation

    /// Make `root` safe to move off iCloud: force every undownloaded placeholder to
    /// materialize (a plain copy of a `*.icloud` stub would relocate an empty
    /// placeholder, not the file), then drop any unresolved iCloud conflict copies,
    /// keeping the current version. A no-op on a non-ubiquitous tree.
    ///
    /// `progress` (0...1) is driven across both sub-phases (download → 0...0.85, conflict scan →
    /// 0.85...1.0) and fired on every real step *and* a per-tick liveness heartbeat while work is
    /// genuinely happening — so the caller's stall detector only trips when nothing is actually
    /// moving, not merely because a phase is opaque. The whole thing bails promptly on cancel.
    public func prepareICloud(at root: String, progress: (@Sendable (Double) -> Void)? = nil) async {
        log?.line("iCloud prep: starting at \(root)")
        await downloadPlaceholders(at: root) { frac in progress?(min(0.85, frac * 0.85)) }
        if Task.isCancelled { log?.line("iCloud prep: cancelled after download phase"); return }
        await resolveConflicts(at: root) { progress?(0.85 + 0.15) }
        log?.line("iCloud prep: finished")
    }

    /// Force-download iCloud placeholder stubs under `root`, polling until none remain. Bounded so
    /// it can never hang the move:
    ///
    /// - Reports a rising fraction whenever the backlog shrinks (a real file materialized).
    /// - Fires a *liveness* heartbeat (re-reporting the current fraction, refreshing the caller's
    ///   "last progress" timestamp) on every tick where iCloud is still working — so a slow but
    ///   live download isn't mistaken for a stall.
    /// - Gives up on *holdouts* — stubs that aren't shrinking and that iCloud reports as errored or
    ///   idle (not actively downloading) — after `holdoutBailSeconds`, and proceeds without them.
    ///   This is the fix for the "stuck at ~50% on Downloading from iCloud then suddenly jumps"
    ///   bug: a stale/orphan stub used to spin the loop to its full ceiling doing nothing.
    /// - Still honors a hard `ceilingSeconds` cap and bails at once on cancel.
    private func downloadPlaceholders(at root: String, progress: (@Sendable (Double) -> Void)? = nil) async {
        #if !canImport(Darwin)
        // iCloud doesn't exist off-Darwin: nothing under a Linux runner can be a ubiquitous
        // placeholder, and corelibs-foundation has none of the ubiquitous-item API.
        return
        #else
        let fm = FileManager.default
        let tick = 0.5
        let ceilingSeconds = 60.0
        let holdoutBailSeconds = 30.0   // no backlog shrink + iCloud not actively pulling ⇒ give up
        var elapsed = 0.0
        var initialCount: Int?
        var lastReported = -1.0
        var bestBacklog = Int.max   // low-water mark: the fewest placeholders seen so far
        var idleSeconds = 0.0

        while elapsed < ceilingSeconds {
            if Task.isCancelled { log?.line("iCloud download: cancelled"); return }
            let pending = Self.placeholderRealURLs(under: root)
            let total = initialCount ?? pending.count
            initialCount = total
            if total == 0 { log?.line("iCloud download: no undownloaded placeholders found"); progress?(1); return }
            if pending.isEmpty {
                log?.line("iCloud download: all \(total) placeholder(s) materialized")
                if lastReported < 1 { progress?(1) }
                return
            }

            let status = Self.classifyPending(pending)
            let step = Self.downloadStep(
                pending: pending.count, total: total, errored: status.errored,
                bestBacklog: bestBacklog, lastReported: lastReported, idleSeconds: idleSeconds,
                tick: tick, holdoutBailSeconds: holdoutBailSeconds, allErroredBailSeconds: 6)
            bestBacklog = step.bestBacklog
            lastReported = step.lastReported
            idleSeconds = step.idleSeconds
            if let report = step.report { progress?(report) }   // monotonic, never negative
            log?.line("iCloud download: \(pending.count)/\(total) still pending "
                + "(no-error \(status.downloading), errored \(status.errored), idle \(status.idle)); "
                + "idle \(String(format: "%.1f", idleSeconds))s")

            // Give up on holdouts so they can't wedge the move (decision in `downloadStep`): stubs
            // iCloud reports as *all errored* won't ever download so we bail fast, otherwise we allow
            // a generous no-new-low grace. The copy step tolerates a leftover stub far better than the
            // user staring at a wedged bar. (This is the "stuck at ~50% then suddenly jumps" fix: a
            // stale/orphan stub used to spin the loop to its full ceiling doing nothing.)
            if step.bail {
                log?.line("iCloud download: ⚠︎ \(pending.count) placeholder(s) made no net progress — "
                    + "proceeding without them. errored=\(status.errored) idle=\(status.idle). "
                    + "holdouts: \(pending.prefix(12).map { $0.lastPathComponent }.joined(separator: ", "))"
                    + (status.firstErrors.isEmpty ? "" : " | errors: \(status.firstErrors.joined(separator: "; "))"))
                return
            }

            for url in pending {
                do { try fm.startDownloadingUbiquitousItem(at: url) }
                catch { log?.line("iCloud download: startDownloading failed for \(url.lastPathComponent): \(error.localizedDescription)") }
            }
            do { try await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000)) } catch { return }  // cancelled
            elapsed += tick
        }
        let leftover = Self.placeholderRealURLs(under: root).count
        log?.line("iCloud download: hit \(Int(ceilingSeconds))s ceiling with \(leftover) still pending — proceeding")
        progress?(max(0, lastReported))
        #endif
    }

    /// Why placeholders are still pending, read from iCloud's per-item download state: how many it
    /// is actively pulling vs. wedged (a download error, or simply not downloading). Drives the
    /// download loop's liveness heartbeat and its give-up-on-holdouts bail. Items whose status is
    /// unreadable (e.g. the real file doesn't exist yet, or the tree isn't ubiquitous) count as
    /// idle. Uses `ubiquitousItemDownloadingStatusKey`/`…ErrorKey` (the non-deprecated keys).
    struct PendingStatus {
        var downloading = 0
        var errored = 0
        var idle = 0
        var firstErrors: [String] = []
    }

    static func classifyPending(_ urls: [URL]) -> PendingStatus {
        var s = PendingStatus()
        #if !canImport(Darwin)
        s.idle = urls.count  // no iCloud off-Darwin — nothing is ever downloading
        return s
        #else
        let keys: Set<URLResourceKey> = [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey]
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            if let error = values?.ubiquitousItemDownloadingError {
                s.errored += 1
                if s.firstErrors.count < 5 {
                    s.firstErrors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            } else if values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                s.downloading += 1   // not present yet, no error ⇒ iCloud should still be fetching it
            } else {
                s.idle += 1
            }
        }
        return s
        #endif
    }

    /// One tick of the placeholder-download decision, factored out *pure* so its two invariants are
    /// unit-testable (`downloadPlaceholders` drives the filesystem/timing around it):
    ///
    /// 1. **Monotonic, non-negative progress** — `report` never decreases and is never < 0, even if
    ///    the observed backlog grows between ticks (iCloud can re-evict a materialized file to a stub
    ///    or create new ones, which would otherwise make a naive `(total - pending)/total` regress or
    ///    go negative once `pending` exceeds the frozen `total`).
    /// 2. **Holdout give-up that survives oscillation** — idle time accrues on every tick that
    ///    doesn't reach a *new low* backlog (`bestBacklog`), not merely a tick-over-tick dip. So a
    ///    backlog that bounces (3,2,3,2,…) still bails instead of spinning to the ceiling. All-errored
    ///    holdouts (which will never download) bail fast; otherwise a generous no-new-low grace.
    struct DownloadStep: Equatable {
        var bestBacklog: Int
        var lastReported: Double
        var idleSeconds: Double
        var report: Double?     // fraction to emit (clamped ≥ 0, monotonic), or nil for "no change"
        var bail: Bool          // give up on the remaining holdouts and proceed
    }

    static func downloadStep(
        pending: Int, total: Int, errored: Int,
        bestBacklog: Int, lastReported: Double, idleSeconds: Double,
        tick: Double, holdoutBailSeconds: Double, allErroredBailSeconds: Double
    ) -> DownloadStep {
        var bestBacklog = bestBacklog
        var lastReported = lastReported
        var idleSeconds = idleSeconds
        var report: Double?
        if pending < bestBacklog {                       // genuine net progress: a new low-water backlog
            bestBacklog = pending
            idleSeconds = 0
            let frac = total > 0 ? Double(total - pending) / Double(total) : 0
            lastReported = max(lastReported, frac)       // monotonic; frac ≥ 0 here since pending ≤ total
            report = max(0, lastReported)
        } else {
            idleSeconds += tick                          // no new low ⇒ accrue idle time
            if errored < pending { report = max(0, lastReported) }   // liveness while not all errored
        }
        let allErrored = pending > 0 && errored == pending
        let bailAfter = allErrored ? allErroredBailSeconds : holdoutBailSeconds
        return DownloadStep(bestBacklog: bestBacklog, lastReported: lastReported,
                            idleSeconds: idleSeconds, report: report, bail: idleSeconds >= bailAfter)
    }

    /// The *visible* item URLs for any iCloud placeholder stubs under `root` that are genuinely
    /// undownloaded. iCloud stores an undownloaded file `foo.txt` as a hidden `.foo.txt.icloud`
    /// stub; the download API wants the real item URL (`foo.txt`), so map back to it.
    ///
    /// A `.icloud` stub whose real file *already exists on disk* is a stale leftover — a known
    /// iCloud quirk where the hidden stub lingers after the content has downloaded (e.g. on a
    /// "Keep Downloaded" tree). Treating those as pending made the download phase spin to its
    /// ceiling with nothing to do, so skip any stub whose real file is already present.
    static func placeholderRealURLs(under root: String) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil) else { return [] }
        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "icloud" {
            var name = url.lastPathComponent
            name.removeLast(".icloud".count)         // strip ".icloud"
            if name.hasPrefix(".") { name.removeFirst() }  // strip the leading dot
            let real = url.deletingLastPathComponent().appendingPathComponent(name)
            if fm.fileExists(atPath: real.path) { continue }  // stale stub — content is downloaded
            urls.append(real)
        }
        return urls
    }

    /// Sum of on-disk allocated sizes under `path` (best-effort; 0 on error). Used to watch a
    /// copy/clone destination grow so the move can report real progress + liveness during an
    /// otherwise-opaque bulk copy. Cheap-ish: a metadata-only walk, no file contents read.
    public static func directoryAllocatedSize(_ path: String) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: keys)
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    /// Resolve any iCloud document conflicts under `root` by keeping the current version
    /// and removing the conflict copies (git is the source of truth, so iCloud's
    /// divergent copies are just noise). Best-effort per file.
    ///
    /// This walks the whole tree calling a per-file iCloud API, which on a large tree is slow and
    /// otherwise opaque — so it checks `Task.isCancelled` every file (making Cancel responsive
    /// instead of wedged) and fires `beat` periodically (refreshing the caller's liveness
    /// timestamp so the UI doesn't flag a busy scan as stalled).
    private func resolveConflicts(at root: String, beat: (@Sendable () -> Void)? = nil) async {
        #if !canImport(Darwin)
        // iCloud file-version conflicts can't exist off-Darwin (no NSFileVersion, no iCloud).
        return
        #else
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil) else { return }
        log?.line("iCloud conflicts: scanning under \(root)")
        var checked = 0
        var resolved = 0
        // `nextObject()` rather than `for case ... in enumerator`: the latter's `makeIterator` is
        // unavailable in an async context, and we want to walk lazily (not materialize a huge tree).
        while let item = enumerator.nextObject() {
            guard let url = item as? URL else { continue }
            if Task.isCancelled { log?.line("iCloud conflicts: cancelled after \(checked) files"); return }
            checked += 1
            if checked % 100 == 0 {
                beat?()
                log?.line("iCloud conflicts: scanned \(checked) files, \(resolved) resolved…")
            }
            guard let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url),
                  !conflicts.isEmpty else { continue }
            for version in conflicts { version.isResolved = true }
            try? NSFileVersion.removeOtherVersionsOfItem(at: url)
            resolved += 1
        }
        log?.line("iCloud conflicts: done — \(checked) files checked, \(resolved) resolved")
        #endif
    }

    // MARK: - Copy / repair / verify / delete

    /// Copy the whole tree to `newRoot`, leaving the source intact (so a failure mid-move
    /// is recoverable). `newRoot` must not already exist.
    public func copyTree(from oldRoot: String, to newRoot: String) throws {
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: oldRoot), to: URL(fileURLWithPath: newRoot))
    }

    /// Repair git's linked-worktree administrative files after the move. The whole tree
    /// (repo + `.nucleic/worktrees`) moves together, so git's two-way links
    /// (`.git/worktrees/<name>/gitdir` ⇄ each worktree's `.git` file) hold stale absolute
    /// paths. Each recorded worktree path gets both directions rewritten; worktrees that didn't
    /// move (outside the tree) are still repaired so their link to the relocated common dir
    /// is fixed.
    ///
    /// Host-git plan 3.12.4 (H3-D71): no host `git worktree repair`, which, with an admin
    /// directory an agent wrote, wrote a `.git` naming it into a folder of the user's; and no
    /// `worktree prune` (the repair leaves nothing stale for the recorded worktrees). Only the given
    /// paths' `.git` files and their own admin directories' `gitdir` are written, by descriptor
    /// (`HostGitWorktreeAdmin.repair`); entries of worktrees the app does not record are left for
    /// the user's own `git worktree repair`. The location of `newRoot` is resolved here, inside the
    /// caller's pending scope (`HostGitTrust.pending`, section 3.2), and a refusal throws.
    ///
    /// Round 6g (review RD, RD6f-2; H3-D137 revised): `worktreePaths` are the caller's RECORDED paths, already filtered
    /// (each opened with no link below a root, kept only when git lists it, compared after resolving only links above
    /// every root, in the APFS fold: `recordedAndListed`) and rewritten into the moved tree; the repair is driven from
    /// them, never from git's listing. Each is opened held by a walk from `/` that follows no link
    /// (`HostGitWorktreeAdmin.repair`), and only its `.git` (by rename onto the name) and its admin entry's `gitdir` inside
    /// `<newC>/worktrees` are written: nothing outside the moved tree or a recorded custom base.
    public func repairGit(newRoot: String, worktreePaths: [String]) async throws {
        let trust = HostGitTrust.current
        let location: HostGitLocation
        switch HostGitLocationResolver.resolve(
            cwd: newRoot, args: ["worktree", "list"], callerEnvironment: [:], trust: trust)
        {
        case .success(.some(let found)): location = found
        case .success(.none): throw HostGitLocationRefusal.noRepository
        case .failure(let refusal): throw refusal
        }
        for path in worktreePaths {
            try HostGitWorktreeAdmin.repair(location: location, worktreePath: path, trust: trust)
        }
    }

    /// Confirm the relocated repo is healthy: it's a git repo, and every expected worktree
    /// is linked and usable. Throws on the first failure so the caller can roll back.
    ///
    /// Round 6h (6h-wiring-B; review Z, Z6g-17): when git's `-z` worktree list cannot be read (its parser refuses the
    /// whole list for one bad admin entry, which may belong to a chat folder that is gone), each given path is checked on
    /// its own instead (``linksBackOnItsOwn(_:location:trust:)``: its `.git` names `<C>/worktrees/<entry>` and that
    /// entry's `gitdir` names the path's `.git` back, both read link-free and bounded), then the same `status` call runs.
    /// A path that fails its own check throws exactly what a path missing from the list throws. One log line says the
    /// fallback was taken. A readable list is used exactly as before; a location that cannot be resolved for the
    /// fallback rethrows the list's error. Windows: the list's error is rethrown (no descriptor walk there).
    public func verify(newRoot: String, worktreePaths: [String]) async throws {
        _ = try await git.checked(["rev-parse", "--show-toplevel"], in: newRoot)
        guard !worktreePaths.isEmpty else { return }
        // Round 6f (review RB, RB-5): the `-z` listing (`GitPromotionSafety.worktrees`), the one the rest of the app reads:
        // a registered worktree whose path holds a line feed could forge a `worktree <path>` line of the line form, and a
        // forged record then counted as a recorded worktree's link. The comparison is by bytes.
        let listed: [GitPromotionSafety.WorktreeEntry]
        do {
            listed = try await GitPromotionSafety.worktrees(in: newRoot, git: git)
        } catch let unreadable as GitPromotionError {
            guard case .worktreesUnreadable = unreadable else { throw unreadable }
            #if os(Windows)
            throw unreadable
            #else
            let trust = HostGitTrust.current
            guard case .success(.some(let location)) = HostGitLocationResolver.resolve(
                cwd: newRoot, args: ["worktree", "list"], callerEnvironment: [:], trust: trust)
            else { throw unreadable }
            log?.line("verify: git's worktree list is unreadable; \(worktreePaths.count) worktree(s) checked one by one")
            for path in worktreePaths {
                guard Self.linksBackOnItsOwn(path, location: location, trust: trust) else {
                    throw GitError.commandFailed(
                        command: "git worktree verify",
                        status: 1, stderr: "worktree not linked after move: \(path)")
                }
                _ = try await git.checked(["status", "--porcelain"], in: path)
            }
            return
            #endif
        }
        let linked = Set(Self.linkedPaths(listed, excluding: newRoot).map { HostPathBytes.PathKey($0) })
        for path in worktreePaths {
            let canon = GitWorktreeManager.canonical(path)
            guard linked.contains(HostPathBytes.PathKey(canon)) else {
                throw GitError.commandFailed(
                    command: "git worktree verify",
                    status: 1, stderr: "worktree not linked after move: \(path)")
            }
            _ = try await git.checked(["status", "--porcelain"], in: path)
        }
    }

    #if !os(Windows)
    /// Round 6h (6h-wiring-B; Z6g-17): whether the worktree at `path` links to the repository at `location` and back, read
    /// without git's list: what ``verify(newRoot:worktreePaths:)`` checks for each path when that list is unreadable.
    ///
    /// The folder is opened and held by a walk from `/` that follows no link (`HostGitHeldDirectory.open(walking:)`, after
    /// `HostGitLocationResolver.linkFreePath` with `trust`, as `HostGitWorktreeAdmin.repair` opens it). Its `.git` must be a
    /// regular file (opened `O_NOFOLLOW`, at most `pointerReadLimit` bytes: `HostGitDescriptorFiles.readRegularFile`)
    /// holding one line `gitdir: <p>` that names `<C>/worktrees/<entry>` (a relative `<p>` taken from the folder, as git
    /// takes it). `<C>`, then `worktrees`, then `<entry>` are opened relative to each other `O_NOFOLLOW`, and the entry's
    /// `gitdir`, read the same way (a relative one taken from the entry), must name `<folder>/.git`. Every comparison is
    /// by bytes (`HostPathBytes.same`, after `HostPathBytes.lexical`); no case or normal form is folded. Anything that
    /// cannot be opened, read or parsed answers false. The common directory's children are checked first, as the repair
    /// checks them (`checkCommonDirectoryChildren`).
    private static func linksBackOnItsOwn(
        _ path: String, location: HostGitLocation, trust: HostGitTrustSnapshot
    ) -> Bool {
        /// One line of a pointer file, without its line end (one `\n`, then one `\r`), valid UTF-8, no NUL or line feed.
        func line(_ data: Data) -> String? {
            var bytes = [UInt8](data)
            if bytes.last == 0x0A { bytes.removeLast() }
            if bytes.last == 0x0D { bytes.removeLast() }
            guard !bytes.isEmpty, !bytes.contains(0x0A), !bytes.contains(0) else { return nil }
            return HostPathBytes.validUTF8(bytes)
        }
        /// `value` made absolute against `base` when it is relative, then lexical; nil as `lexical`.
        func absolute(_ value: String, from base: String) -> String? {
            value.utf8.first == HostPathBytes.slash ? HostPathBytes.lexical(value) : HostPathBytes.lexical(base + "/" + value)
        }
        guard let walked = HostGitLocationResolver.linkFreePath(path, trust: trust),
              HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) == nil,
              let folder = try? HostGitHeldDirectory.open(walking: walked)
        else { return false }
        let pointer: Data? = withExtendedLifetime(folder) {
            try? HostGitDescriptorFiles.readRegularFile(
                named: ".git", in: folder.descriptor, limit: HostGitLocationResolver.pointerReadLimit)
        }
        let prefix = Array("gitdir: ".utf8)
        guard let pointer, let text = line(pointer), text.utf8.starts(with: prefix),
              let target = absolute(String(decoding: Array(text.utf8.dropFirst(prefix.count)), as: UTF8.self), from: walked),
              let worktrees = HostPathBytes.lexical(location.commonDirectory + "/worktrees"),
              HostPathBytes.same(HostPathBytes.parent(target), worktrees)
        else { return false }
        let entry = HostPathBytes.lastComponent(target)
        guard HostPathBytes.isComponent(entry),
              let common = try? HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        else { return false }
        defer { HostGitDescriptorFiles.close(common) }
        guard let list = try? HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common) else { return false }
        defer { HostGitDescriptorFiles.close(list) }
        guard let admin = try? HostGitDescriptorFiles.openDirectory(named: entry, in: list) else { return false }
        defer { HostGitDescriptorFiles.close(admin) }
        guard let back = try? HostGitDescriptorFiles.readRegularFile(
                  named: "gitdir", in: admin, limit: HostGitLocationResolver.pointerReadLimit),
              let backText = line(back),
              let backLink = absolute(backText, from: target),
              let expected = HostPathBytes.lexical(walked + "/.git")
        else { return false }
        return HostPathBytes.same(backLink, expected)
    }
    #endif

    /// The repo's currently linked worktree paths (excluding the main checkout), canonical.
    /// Read from the still-valid source before the move so we know exactly which worktrees
    /// to remap — authoritative regardless of what the metadata DB believes.
    ///
    /// Round 6f (review RB, RB-5): read with `-z` (`GitPromotionSafety.worktrees(in:git:)`; a listing git did not write in
    /// that form throws), so a registration an agent forged with a line feed in its path cannot add a line of its own.
    /// The caller still keeps only the worktrees the app records (`AppStore.runMove`).
    public func linkedWorktrees(in root: String) async throws -> [String] {
        Self.linkedPaths(try await GitPromotionSafety.worktrees(in: root, git: git), excluding: root)
    }

    /// The canonical paths of `entries` except the main checkout `root`, deduplicated and sorted by bytes.
    private static func linkedPaths(_ entries: [GitPromotionSafety.WorktreeEntry], excluding root: String) -> [String] {
        let main = HostPathBytes.PathKey(GitWorktreeManager.canonical(root))
        var found: Set<HostPathBytes.PathKey> = []
        for entry in entries {
            let key = HostPathBytes.PathKey(GitWorktreeManager.canonical(entry.path))
            if key != main { found.insert(key) }
        }
        return found.sorted().compactMap { $0.string }
    }

    /// Round 6g (decision e, H3-D137 revised): the recorded paths among `recorded` that git lists in `listed` (§3 W4).
    ///
    /// Each path's key is `HostPathBytes.apfsFoldKey` of `HostGitLocationResolver.linkFreePath(_, trust:)`: only links
    /// ABOVE every agent-writable root are resolved (the user's and the system's, `/var` → `/private/var`), a link below a
    /// root gives no key, and the fold makes the precomposed and decomposed spellings (git records descriptor-made
    /// worktrees decomposed) and APFS's case one key. No link an agent can make decides "recorded" (planner's decision 4).
    /// A path with no key never matches. The elements of `recorded` are returned as recorded, in their order.
    /// Round 6j (review S, S6i-5): the key is `HostPathBytes.containmentKey` (the APFS fold, and a leading
    /// `/System/Volumes/Data/<firmlinked entry>` read as `/<entry>`), so a worktree git lists under the data volume's name
    /// (git keeps the spelling it was given, facts2 D(M-d)) matches the one Nucleic recorded under `/Users/…`.
    static func recordedAndListed(recorded: [String], listed: [String], trust: HostGitTrustSnapshot) -> [String] {
        func key(_ path: String) -> HostPathBytes.PathKey? {
            HostGitLocationResolver.linkFreePath(path, trust: trust).map(HostPathBytes.containmentKey)
        }
        let listedKeys = Set(listed.compactMap(key))
        return recorded.filter { path in key(path).map(listedKeys.contains) ?? false }
    }

    /// Round 6g (decision e/h): the identity of the folder `path`, its parent opened link-free; nil when it is not one.
    ///
    /// The parent is opened and held by `WorktreeFolders.open(_, creating: false)` (no link below a root, walked from `/`
    /// following no link); the identity is the entry's own (`fstatat … AT_SYMLINK_NOFOLLOW` relative to that descriptor),
    /// so a link at the name, a file or a missing entry gives nil. Windows: the folder's attributes by path.
    static func folderIdentity(_ path: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeDirectory,
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return SessionFileOpen.Identity(device: device, inode: inode)
        #else
        guard let place = Self.parentAndName(path),
              let held = try? WorktreeFolders.open(place.parent, creating: false)
        else { return nil }
        return held.childFolderIdentity(place.name)
        #endif
    }

    /// Round 6g (review RD, RD6f-6; H3-D137 revised): removes `path` through descriptors while it is still the folder
    /// `expected` names (the identity taken when the move began, or right after the copy).
    ///
    /// The parent is opened and held by `WorktreeFolders.open(_, creating: false)` (no link below a root; its refusal
    /// throws), then `HostGitDescriptorFiles.removeTree(named:in:expected:)` removes the folder relative to it: its top is
    /// opened `O_NOFOLLOW` and must have `expected`'s identity (`ESTALE` otherwise, nothing removed; a link or file at the
    /// name `ENOTDIR`), nothing on another device is entered (`EXDEV`). A missing folder is not an error. Replaces the
    /// round-6f `remove(_:)`, which deleted by path and so followed a parent swapped for a link during the copy. Windows:
    /// by path, after comparing the identity.
    ///
    /// Round 6k, H3-D222 (RJ3-4 b): with `clearingTopLocks` (passed `true` ONLY by the move's removal of its own NEW copy,
    /// which Nucleic made and may unlock) the top folder is first opened by descriptor below the held parent
    /// (`O_DIRECTORY | O_NOFOLLOW`, identity equal to `expected`), its `UF_IMMUTABLE` and `UF_APPEND` bits are cleared
    /// (Darwin) and `u+rwx` is added to its mode, so a copy that took a locked or read-only original's metadata can be
    /// removed. Any failure of that step is ignored: the removal then reports as before. The ORIGINAL is never unlocked.
    /// Windows ignores the parameter.
    func remove(_ path: String, expected: SessionFileOpen.Identity, clearingTopLocks: Bool = false) throws {
        #if os(Windows)
        guard Self.folderIdentity(path) == expected else {
            throw GitError.commandFailed(
                command: "remove", status: 1, stderr: "the folder changed after the move began; it was kept")
        }
        try FileManager.default.removeItem(atPath: path)
        #else
        guard let place = Self.parentAndName(path) else { throw HostGitRefusal.linkedFolder(.worktree) }
        let held = try WorktreeFolders.open(place.parent, creating: false)
        if clearingTopLocks {
            withExtendedLifetime(held) {
                Self.clearTopLocks(named: place.name, in: held.descriptor, expected: expected)
            }
        }
        _ = try withExtendedLifetime(held) {
            try HostGitDescriptorFiles.removeTree(named: place.name, in: held.descriptor, expected: expected)
        }
        #endif
    }

    #if !os(Windows)
    /// Round 6k, H3-D222 (RJ3-4 b; k-move-unlock: the call to this): the top folder `name` of the held `parent`, opened
    /// `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` (a link or file there fails to open; nothing is followed), is unlocked and made
    /// writable by descriptor, only while it is the folder `expected` names. Every failure is ignored.
    private static func clearTopLocks(named name: String, in parent: Int32, expected: SessionFileOpen.Identity) {
        var opened: Int32
        repeat {
            opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while opened < 0 && errno == EINTR
        guard opened >= 0 else { return }
        defer { HostGitDescriptorFiles.close(opened) }
        guard SessionFileOpen.identity(ofDescriptor: opened) == expected else { return }
        var info = stat()
        guard fstat(opened, &info) == 0 else { return }
        #if canImport(Darwin)
        // The immutable and append-only bits first: an immutable folder answers `EPERM` to `fchmod`.
        let locks: UInt32 = 0x0000_0002 | 0x0000_0004
        if info.st_flags & locks != 0 { _ = fchflags(opened, info.st_flags & ~locks) }
        #endif
        _ = fchmod(opened, (info.st_mode & 0o7777) | 0o700)
    }
    #endif

    /// The parent and last component of the absolute path `path` after `HostPathBytes.lexical`, cut by bytes; nil for `/`,
    /// a relative path or a last component that is not one name.
    private static func parentAndName(_ path: String) -> (parent: String, name: String)? {
        guard let lexical = HostPathBytes.lexical(path), lexical.utf8.first == HostPathBytes.slash,
              let parent = HostPathBytes.parent(lexical)
        else { return nil }
        let name = HostPathBytes.lastComponent(lexical)
        guard HostPathBytes.isComponent(name) else { return nil }
        return (parent: parent, name: name)
    }

    /// Round 6h (H3-D165; Z6g-15): makes the folder `path` exclusively in its parent opened link-free; its identity, taken at
    /// creation. Throws (`EEXIST` included) and makes nothing otherwise.
    ///
    /// Round 6h (W4): the parent is opened and held by `WorktreeFolders.open(_, creating: false)` (no link below an
    /// agent-writable root, walked from `/` following no link; its refusal, M29, or `ENOENT` for a missing parent is
    /// thrown). `mkdirat(parent, name, 0700)` never follows a link at the name and fails with `EEXIST` for an entry of
    /// any kind, a dangling link included: an existing destination is never touched. The new folder is then opened
    /// relative to the held parent (`O_DIRECTORY | O_NOFOLLOW`) and its identity taken from THAT descriptor (`fstat`), so
    /// it equals what ``folderIdentity(_:)`` gives for it. Every errno is thrown as `SessionFileOpen.Failure`. Should the
    /// open fail after the `mkdirat` (the name swapped in that instant), the folder is left where it is (nothing is
    /// removed by name) and the open's errno is thrown. Windows: `createDirectory` by path, then the identity by path.
    /// Round 6i (review Z, Z6h-10): made 0700, not 0755: nobody else can enter it while the copy fills it; the copy's
    /// metadata step (`copyContents`) then gives it the source folder's own mode.
    static func reserveDestination(_ path: String) throws -> SessionFileOpen.Identity {
        #if os(Windows)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        guard let identity = folderIdentity(path) else { throw SessionFileOpen.Failure(code: EIO) }
        return identity
        #else
        guard let place = Self.parentAndName(path), let name = HostPathBytes.kernelPath(place.name) else {
            throw SessionFileOpen.Failure(code: EINVAL)
        }
        let held = try WorktreeFolders.open(place.parent, creating: false)
        return try withExtendedLifetime(held) { () throws -> SessionFileOpen.Identity in
            guard mkdirat(held.descriptor, name, 0o700) == 0 else { throw SessionFileOpen.Failure(code: errno) }
            let made = openat(held.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard made >= 0 else { throw SessionFileOpen.Failure(code: errno) }
            defer { HostGitDescriptorFiles.close(made) }
            guard let identity = SessionFileOpen.identity(ofDescriptor: made) else {
                throw SessionFileOpen.Failure(code: EIO)
            }
            return identity
        }
        #endif
    }

    /// Round 6h (Z6g-15): copies every entry of `oldRoot` into the existing folder `newRoot`, then its top-level metadata.
    ///
    /// Round 6h (W4): `newRoot` is the folder ``reserveDestination(_:)`` made; it is copied INTO, never created or replaced
    /// here. Each top-level entry of `oldRoot` (hidden ones included: `.git`, `.nucleic`, …) is copied by
    /// `FileManager.copyItem` to `newRoot/<entry>` (a link is copied as a link); the first failure throws (the caller
    /// removes the reserved folder through the identity taken at creation). Then the top folder's own metadata: on Darwin
    /// `copyfile(oldRoot, newRoot, nil, COPYFILE_METADATA)` (mode, flags, ACL, extended attributes such as a Finder tag;
    /// nothing below the folder), and everywhere the source's POSIX permissions and modification date set on `newRoot`.
    /// A failure in that metadata step is logged, not thrown. An empty source copies nothing and still takes the metadata.
    /// Round 6j (review A, A6i-6; H3-D205; switch of the decision): `takingTopMetadata: false` (a convert's staged copy)
    /// takes only the top folder's ACL and extended attributes (Darwin `COPYFILE_ACL | COPYFILE_XATTR`; nothing elsewhere)
    /// and leaves its mode, flags and dates alone: a read-only (0555) or locked (`uchg`) top folder cannot be renamed into
    /// another parent (measured, facts2 E(8): `EACCES`, `EPERM`), so `renameStagedCopy` applies those AFTER its rename,
    /// through a descriptor of the copy (`StagedConvert.sourceTop`).
    func copyContents(from oldRoot: String, into newRoot: String, takingTopMetadata: Bool = true) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(atPath: oldRoot)
        log?.line("copy: \(children.count) top-level item(s) into the reserved destination")
        for child in children {
            try fm.copyItem(
                atPath: (oldRoot as NSString).appendingPathComponent(child),
                toPath: (newRoot as NSString).appendingPathComponent(child))
        }
        #if canImport(Darwin)
        let topFlags = takingTopMetadata ? COPYFILE_METADATA : (COPYFILE_ACL | COPYFILE_XATTR)
        if copyfile(oldRoot, newRoot, nil, copyfile_flags_t(topFlags)) != 0 {
            log?.line("copy: the top folder's metadata was not copied (errno \(errno))")
        }
        #endif
        guard takingTopMetadata else { return }
        do {
            let source = try fm.attributesOfItem(atPath: oldRoot)
            var kept: [FileAttributeKey: Any] = [:]
            if let mode = source[.posixPermissions] { kept[.posixPermissions] = mode }
            if let date = source[.modificationDate] { kept[.modificationDate] = date }
            if !kept.isEmpty { try fm.setAttributes(kept, ofItemAtPath: newRoot) }
        } catch {
            log?.line("copy: the top folder's mode and date were not set: \(String(reflecting: error))")
        }
    }

    /// Round 6j (A6i-6, H3-D205): the source project folder's own mode, flags and dates, read by `lstat` when the convert's
    /// copy is staged, and applied to the moved copy by `renameStagedCopy` after its rename, by descriptor.
    struct TopMetadata: Sendable, Equatable {
        /// The permission bits (`st_mode & 07777`).
        let mode: UInt32
        /// The file flags (`st_flags`: `uchg`, `hidden`, …); always 0 where the platform has none.
        let flags: UInt32
        let accessSeconds: Int
        let accessNanoseconds: Int
        let modificationSeconds: Int
        let modificationNanoseconds: Int

        /// Round 6k, H3-D222: the file flags a user may set (`UF_SETTABLE`, the low 16 bits: `UF_NODUMP`, `UF_IMMUTABLE`,
        /// `UF_APPEND`, `UF_OPAQUE`, `UF_HIDDEN`...). `read` keeps the whole `st_flags`; `apply` is the one place the mask
        /// is taken.
        static let userSettableFlags: UInt32 = 0x0000_FFFF

        #if !os(Windows)
        /// `lstat(path)`; nil when it fails or `path` is not a folder.
        static func read(_ path: String) -> TopMetadata? {
            guard let kernel = HostPathBytes.kernelPath(path) else { return nil }
            var info = stat()
            guard lstat(kernel, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            #if canImport(Darwin)
            return TopMetadata(
                mode: UInt32(info.st_mode & 0o7777), flags: info.st_flags,
                accessSeconds: Int(info.st_atimespec.tv_sec), accessNanoseconds: Int(info.st_atimespec.tv_nsec),
                modificationSeconds: Int(info.st_mtimespec.tv_sec),
                modificationNanoseconds: Int(info.st_mtimespec.tv_nsec))
            #else
            return TopMetadata(
                mode: UInt32(info.st_mode & 0o7777), flags: 0,
                accessSeconds: Int(info.st_atim.tv_sec), accessNanoseconds: Int(info.st_atim.tv_nsec),
                modificationSeconds: Int(info.st_mtim.tv_sec), modificationNanoseconds: Int(info.st_mtim.tv_nsec))
            #endif
        }

        /// Applies the dates, then the mode, then (Darwin) the flags LAST (an immutable flag set first would block the
        /// other two) to the folder open at `descriptor`; the errno of the first call that failed, or 0. Each call is still
        /// tried after an earlier one failed.
        func apply(to descriptor: Int32) -> Int32 {
            var firstFailure: Int32 = 0
            var times = [
                timespec(tv_sec: accessSeconds, tv_nsec: accessNanoseconds),
                timespec(tv_sec: modificationSeconds, tv_nsec: modificationNanoseconds),
            ]
            if futimens(descriptor, &times) != 0, firstFailure == 0 { firstFailure = errno }
            if fchmod(descriptor, mode_t(mode)) != 0, firstFailure == 0 { firstFailure = errno }
            #if canImport(Darwin)
            // Round 6k, H3-D222 (RJ3-4 a; measured facts3 C; k-flags-mask: the mask): only the USER-settable bits are
            // re-applied. `fchflags` with a value that holds a system bit (`SF_ARCHIVED`, `SF_RESTRICTED`, ...) fails
            // ENTIRELY with `EPERM`, and the user bits in the same call (`uchg`, `hidden`) would be lost with it.
            let settable = flags & Self.userSettableFlags
            if settable != 0, fchflags(descriptor, settable) != 0, firstFailure == 0 { firstFailure = errno }
            #endif
            return firstFailure
        }
        #endif
    }

    // MARK: - Round 6i (review Z, Z6h-1; H3-D179): the staged convert into Nucleic Control

    /// A convert's copy staged in the app's own data folder, and the held folders its one rename needs.
    ///
    /// The control base is a folder every Nucleic Control chat can write (the shared Control container mounts it), so a
    /// convert never copies into it by path (MF-Z4, measured: the copy's metadata step followed a link planted there).
    /// The copy is made in `<realpath(data root)>/host-git/staging/<pid>-<uuid>/<name>` (outside every agent-writable
    /// root, this user's own, 0700), by path (the folder is the app's: nothing else writes it), and then moved into the
    /// control base by ONE exclusive rename between the two held folders (`renameStagedCopy`). A rename keeps the inode,
    /// so `copyIdentity` is the moved project folder's identity in the control base too.
    struct StagedConvert: Sendable {
        /// `<realpath(data root)>/host-git/staging`, held (the runner's staging root, made and checked by the same rule).
        let stagingRoot: HostGitHeldDirectory
        /// The convert's own call folder `<pid>-<uuid>` in it (made 0700 by `mkdirat`, held). The launch sweep removes such
        /// a folder once its process is gone (`GitRunner.sweepStagingAtLaunch`).
        let folder: HostGitHeldDirectory
        /// The copy's top folder name in `folder`: the project folder's last component, its name in the control base.
        let name: String
        /// `folder.path + "/" + name`: what the copy writes INTO and the heartbeat watches.
        let copyPath: String
        /// The identity (device, inode) of the copy's top folder, taken at its `mkdirat` by `fstat` of an `O_NOFOLLOW` open.
        let copyIdentity: SessionFileOpen.Identity
        /// The Nucleic Control base, held link-free (`WorktreeFolders.open(_, creating: true)`).
        let controlBase: HostGitHeldDirectory
        /// Round 6j (A6i-6, H3-D205): the source project folder's mode, flags and dates (`TopMetadata.read`, by `lstat`
        /// when the copy was staged), applied to the moved copy by `renameStagedCopy` after its rename; nil: none applied.
        let sourceTop: TopMetadata?
    }

    /// Why `stageConvertCopy` made no staged copy.
    enum StagedConvertFailure: Error, Equatable {
        /// The staging folder and the control base are on two volumes: no single rename can move the copy (M71).
        case acrossVolumes
        /// The staging folder or the control base could not be made, opened or used; the `errno` (`EPERM` for a staging
        /// folder inside an agent-writable root or not this user's own).
        case unavailable(Int32)
    }

    /// Round 6i (Z6h-1, H3-D179): makes the staged copy's folders for a convert into `controlBase`, before anything is
    /// copied. Throws and leaves nothing of its own when any step fails.
    /// 1. The staging root the runner's staged set-ups use, by the runner's own call (round 6j, A6i-7:
    ///    `GitRunner.HostGitSetupStaging.root(trust:dataRoot:creating: true)`): `<realpath(dataRoot)>/host-git/staging`;
    ///    refused (`EPERM`) when the data root's lexical or `realpath` spelling puts it in an agent-writable folder; opened
    ///    by a walk from `/` that follows no link, made 0700 where missing; owned by `getuid()` or refused (`ENOENT` for
    ///    every failure but the root's: the runner's `Failure.unavailable` carries no errno); its mode narrowed to 0700.
    /// 2. The control base, held: `WorktreeFolders.open(controlBase, creating: true)` (no link below an agent-writable
    ///    root; a walk from `/` that follows no link).
    /// 3. The two must lie on one device (DEBUG: `GitRunner.HostGitTestHooks.sameDeviceOverride` answers instead when set,
    ///    the seam the staged set-ups' own device check reads); otherwise `.acrossVolumes` before anything is made.
    /// 4. In the staging root the call folder `<pid>-<uuid>` (`mkdirat` 0700, opened `O_NOFOLLOW`, held), the name pattern
    ///    the launch sweep removes once this process is gone; in that, `name` (`mkdirat` 0700), its identity by `fstat` of
    ///    an `O_NOFOLLOW` open.
    /// One log line for a refusal before the copy: `hostgit.convert.staged result=<across-volumes|failed>` (no path).
    /// Windows: `.unavailable(EINVAL)` (no descriptor calls there; `runMove` never stages on Windows).
    /// Round 6j (A6i-6): `source`, the project folder being converted, gives `sourceTop` (`TopMetadata.read`); nil gives none.
    static func stageConvertCopy(
        name: String, dataRoot: URL, controlBase: String,
        trust: HostGitTrustSnapshot = HostGitTrust.current, source: String? = nil
    ) throws -> StagedConvert {
        #if os(Windows)
        throw StagedConvertFailure.unavailable(EINVAL)
        #else
        func failed(_ code: Int32) -> StagedConvertFailure {
            HostGitNotices.log("hostgit.convert.staged result=failed errno=\(code)", dedupeKey: nil)
            return .unavailable(code)
        }
        guard HostPathBytes.isComponent(name) else { throw failed(EINVAL) }
        // Round 6j (review A, A6i-7): the runner's own staging root (`GitRunner.HostGitSetupStaging.root`), no longer a
        // mirror of its lines: it asks the data root's lexical AND `realpath` spelling (SP-S16, H3-D187), makes the folder
        // 0700, checks it is this user's own, and sweeps dead processes' call folders (this pid's are spared).
        let stagingRoot: HostGitHeldDirectory
        do {
            stagingRoot = try GitRunner.HostGitSetupStaging.root(trust: trust, dataRoot: dataRoot, creating: true)
        } catch GitRunner.HostGitSetupStaging.Failure.insideRoot {
            throw failed(EPERM)
        } catch {
            throw failed(ENOENT)
        }
        let base: HostGitHeldDirectory
        do {
            base = try WorktreeFolders.open(controlBase, creating: true)
        } catch let failure as SessionFileOpen.Failure {
            throw failed(failure.code)
        } catch GitError.commandFailed(_, let status, _) {
            throw failed(status)   // `WorktreeFolders.open`'s failed `mkdir` carries the errno as its status
        } catch {
            throw failed(ELOOP)    // M29: a link or a non-folder on the control base's path
        }
        guard Self.onOneDevice(stagingRoot, base) else {
            HostGitNotices.log("hostgit.convert.staged result=across-volumes", dedupeKey: nil)
            throw StagedConvertFailure.acrossVolumes
        }
        let folder: HostGitHeldDirectory
        do {
            folder = try stagingRoot.makeChild(named: "\(getpid())-\(UUID().uuidString)", mode: 0o700)
        } catch let failure as SessionFileOpen.Failure {
            throw failed(failure.code)
        } catch {
            throw failed(EIO)
        }
        let made: (descriptor: Int32, identity: SessionFileOpen.Identity)
        do {
            made = try withExtendedLifetime(folder) {
                try HostGitDescriptorFiles.makeDirectory(named: name, in: folder.descriptor, mode: 0o700)
            }
        } catch let failure as SessionFileOpen.Failure {
            // `folder` is empty and released here: its `deinit` removes it (an empty folder this call made).
            throw failed(failure.code)
        } catch {
            throw failed(EIO)
        }
        HostGitDescriptorFiles.close(made.descriptor)
        return StagedConvert(
            stagingRoot: stagingRoot, folder: folder, name: name, copyPath: folder.path + "/" + name,
            copyIdentity: made.identity, controlBase: base, sourceTop: source.flatMap(TopMetadata.read))
        #endif
    }

    /// Round 6i (Z6h-1, H3-D179): moves the staged copy into the control base by ONE exclusive rename between the two held
    /// folders (`HostGitDescriptorFiles.renameExclusive`: Darwin `renameatx_np(…, RENAME_EXCL)`), never replacing an entry
    /// at `name` there (a folder, or a link an agent planted: `EEXIST`, nothing moved; the caller removes the staged
    /// copy). Every errno is thrown as `SessionFileOpen.Failure`. After the rename the empty call folder `<pid>-<uuid>` is
    /// removed (`unlinkat(…, AT_REMOVEDIR)` through the held staging root; a failure is one log line, the launch sweep takes
    /// it later). One log line: `hostgit.convert.staged result=<renamed|exists|failed>` (no path). Windows: throws
    /// `EINVAL` (never reached).
    /// Round 6j (A6i-6, H3-D205): before the rename the staged copy's top folder is opened relative to the held call
    /// folder (`O_DIRECTORY | O_NOFOLLOW`) and must be `copyIdentity` (else `ESTALE`, nothing moved); after a successful
    /// rename `sourceTop` is applied through THAT descriptor (it stays valid across the rename): dates, mode, then the
    /// flags last; never by path in the control base. A failure there is one log line
    /// (`hostgit.convert.staged metadata=failed errno=<n>`), not a failure of the convert (the copy has landed).
    static func renameStagedCopy(_ staged: StagedConvert) throws {
        #if os(Windows)
        throw SessionFileOpen.Failure(code: EINVAL)
        #else
        guard let kernelName = HostPathBytes.kernelPath(staged.name) else { throw SessionFileOpen.Failure(code: EINVAL) }
        let top = withExtendedLifetime(staged) {
            openat(staged.folder.descriptor, kernelName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard top >= 0 else {
            let code = errno
            HostGitNotices.log("hostgit.convert.staged result=failed errno=\(code)", dedupeKey: nil)
            throw SessionFileOpen.Failure(code: code)
        }
        defer { HostGitDescriptorFiles.close(top) }
        guard SessionFileOpen.identity(ofDescriptor: top) == staged.copyIdentity else {
            HostGitNotices.log("hostgit.convert.staged result=failed errno=\(ESTALE)", dedupeKey: nil)
            throw SessionFileOpen.Failure(code: ESTALE)
        }
        do {
            try withExtendedLifetime(staged) {
                try HostGitDescriptorFiles.renameExclusive(
                    named: staged.name, in: staged.folder.descriptor, to: staged.name, in: staged.controlBase.descriptor)
            }
        } catch let failure as SessionFileOpen.Failure {
            HostGitNotices.log(
                failure.code == EEXIST
                    ? "hostgit.convert.staged result=exists"
                    : "hostgit.convert.staged result=failed errno=\(failure.code)",
                dedupeKey: nil)
            throw failure
        }
        HostGitNotices.log("hostgit.convert.staged result=renamed", dedupeKey: nil)
        if let sourceTop = staged.sourceTop {
            let code = sourceTop.apply(to: top)
            if code != 0 { HostGitNotices.log("hostgit.convert.staged metadata=failed errno=\(code)", dedupeKey: nil) }
        }
        let code = Self.removeCallFolder(of: staged)
        if code != 0, code != ENOENT {
            HostGitNotices.log("hostgit.convert.staged folder=kept errno=\(code)", dedupeKey: nil)
        }
        #endif
    }

    /// Round 6i (Z6h-1): removes the staged copy (a failed or cancelled convert), only while `<folder>/<name>` is still the
    /// folder `copyIdentity` names (`HostGitDescriptorFiles.removeTree(named:in:expected:)`, relative to the held call
    /// folder: never by path), then the call folder itself (empty only). A failure is logged; whatever stays is in the
    /// app's staging folder, which the launch sweep empties once this process is gone. Synchronous and possibly long (a
    /// whole project's copy): callers on the main actor run it in a detached task. Windows: nothing (never reached).
    func removeStagedCopy(_ staged: StagedConvert) {
        #if !os(Windows)
        do {
            _ = try withExtendedLifetime(staged) {
                try HostGitDescriptorFiles.removeTree(
                    named: staged.name, in: staged.folder.descriptor, expected: staged.copyIdentity)
            }
        } catch {
            log?.line("convert: the staged copy was not removed now (\(String(reflecting: error))); "
                + "Nucleic's next start removes it")
        }
        let code = Self.removeCallFolder(of: staged)
        if code != 0, code != ENOENT {
            log?.line("convert: the staging call folder was not removed now (errno \(code)); Nucleic's next start removes it")
        }
        #endif
    }

    #if !os(Windows)
    /// `unlinkat(<staging root>, <pid>-<uuid>, AT_REMOVEDIR)`: the kernel removes only an EMPTY folder. 0, or the errno.
    private static func removeCallFolder(of staged: StagedConvert) -> Int32 {
        let folderName = HostPathBytes.lastComponent(staged.folder.path)
        guard HostPathBytes.isComponent(folderName), let kernel = HostPathBytes.kernelPath(folderName) else { return EINVAL }
        return withExtendedLifetime(staged) { () -> Int32 in
            unlinkat(staged.stagingRoot.descriptor, kernel, AT_REMOVEDIR) == 0 ? 0 : errno
        }
    }

    /// Whether the two held folders lie on one device (a rename between them can succeed). DEBUG: the task-local
    /// `GitRunner.HostGitTestHooks.sameDeviceOverride` answers instead when set.
    private static func onOneDevice(_ first: HostGitHeldDirectory, _ second: HostGitHeldDirectory) -> Bool {
        #if DEBUG
        if let forced = GitRunner.HostGitTestHooks.sameDeviceOverride { return forced }
        #endif
        return first.identity.device == second.identity.device
    }
    #endif

    // MARK: - Renaming a project folder in place (a Nucleic Control project follows its name)

    /// What `inPlaceRenameTarget` found at the name a folder is to take.
    enum InPlaceRenameTarget: Equatable {
        /// Nothing is at the name.
        case free
        /// The name is another spelling of the folder itself (a case-insensitive volume: `Repo` and `repo`).
        case sameFolder
        /// Something else is at the name.
        case taken
    }

    /// What is at `name` in the folder `parent` (held link-free), compared with the folder `expected` names; nil when the
    /// parent cannot be opened or `name` is not one name. Windows: by path.
    static func inPlaceRenameTarget(
        parent: String, name: String, expected: SessionFileOpen.Identity
    ) -> InPlaceRenameTarget? {
        #if os(Windows)
        let path = (parent as NSString).appendingPathComponent(name)
        guard (try? FileManager.default.attributesOfItem(atPath: path)) != nil else { return .free }
        return folderIdentity(path) == expected ? .sameFolder : .taken
        #else
        guard HostPathBytes.isComponent(name), let kernel = HostPathBytes.kernelPath(name),
              let held = try? WorktreeFolders.open(parent, creating: false)
        else { return nil }
        return withExtendedLifetime(held) { () -> InPlaceRenameTarget in
            var info = stat()
            guard fstatat(held.descriptor, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno == ENOENT ? .free : .taken
            }
            return held.childFolderIdentity(name) == expected ? .sameFolder : .taken
        }
        #endif
    }

    /// Renames the folder `from` in `parent` to `to` in the same parent, only while `from` is still the folder `expected`
    /// names, and never over anything at `to`.
    ///
    /// The parent is opened and held by `WorktreeFolders.open(_, creating: false)` (no link below an agent-writable root:
    /// the Nucleic Control base is one, so nothing is done there by path). `from` must be a real folder with `expected`'s
    /// identity (`ESTALE` otherwise, nothing renamed). The rename is `HostGitDescriptorFiles.renameExclusive` from the held
    /// parent to itself (Darwin `renameatx_np(…, RENAME_EXCL)`): an entry at `to` of any kind, a link an agent planted
    /// included, fails with `EEXIST` and nothing moves. When `to` is another spelling of the same folder (a
    /// case-insensitive volume), the folder goes through a hidden temporary name, each step exclusive; a failure of the
    /// second step renames it back to `from`. A rename keeps the inode, so `expected` names the folder at `to` afterwards.
    /// Every errno is thrown as `SessionFileOpen.Failure`. Windows: `FileManager.moveItem` by path after the identity check.
    static func renameFolderInPlace(
        parent: String, from: String, to: String, expected: SessionFileOpen.Identity
    ) throws {
        #if os(Windows)
        let source = (parent as NSString).appendingPathComponent(from)
        guard folderIdentity(source) == expected else { throw SessionFileOpen.Failure(code: ESTALE) }
        try FileManager.default.moveItem(atPath: source, toPath: (parent as NSString).appendingPathComponent(to))
        #else
        guard HostPathBytes.isComponent(from), HostPathBytes.isComponent(to) else {
            throw SessionFileOpen.Failure(code: EINVAL)
        }
        let held = try WorktreeFolders.open(parent, creating: false)
        try withExtendedLifetime(held) {
            guard held.childFolderIdentity(from) == expected else { throw SessionFileOpen.Failure(code: ESTALE) }
            guard held.childFolderIdentity(to) == expected else {
                try HostGitDescriptorFiles.renameExclusive(named: from, in: held.descriptor, to: to, in: held.descriptor)
                return
            }
            // `to` is `from` in another case on a case-insensitive volume: through a temporary name.
            let temporary = ".\(to).renaming-\(UUID().uuidString.prefix(8).lowercased())"
            try HostGitDescriptorFiles.renameExclusive(named: from, in: held.descriptor, to: temporary, in: held.descriptor)
            do {
                try HostGitDescriptorFiles.renameExclusive(
                    named: temporary, in: held.descriptor, to: to, in: held.descriptor)
            } catch {
                try? HostGitDescriptorFiles.renameExclusive(
                    named: temporary, in: held.descriptor, to: from, in: held.descriptor)
                throw error
            }
        }
        #endif
    }

    /// Round 6h (Z6g-17): `repairGit`, but a recorded path whose admin entry cannot be found, or whose repair throws, is
    /// skipped and logged instead of failing the whole repair; returns the skipped paths. A failure to resolve `newRoot`
    /// still throws.
    ///
    /// Round 6h (W4): the body of ``repairGit(newRoot:worktreePaths:)`` (the location of `newRoot` resolved in the caller's
    /// pending scope; each recorded path repaired by `HostGitWorktreeAdmin.repair`, which finds the admin entry itself and
    /// writes only `<path>/.git` and `<newC>/worktrees/<listed>/gitdir`, by descriptor, following no link), with one
    /// `do`/`catch` per path: an entry it cannot find (`ENOENT`), a path that is a link below a root (`pointerMismatch`) or
    /// any other failure of that one path is logged (`relink skipped: <path, escaped>: <error>`) and the path returned,
    /// and the next path is still repaired. The skipped paths are returned in their given order.
    func repairGitSkipping(newRoot: String, worktreePaths: [String]) async throws -> [String] {
        let trust = HostGitTrust.current
        let location: HostGitLocation
        switch HostGitLocationResolver.resolve(
            cwd: newRoot, args: ["worktree", "list"], callerEnvironment: [:], trust: trust)
        {
        case .success(.some(let found)): location = found
        case .success(.none): throw HostGitLocationRefusal.noRepository
        case .failure(let refusal): throw refusal
        }
        var skipped: [String] = []
        for path in worktreePaths {
            do {
                try HostGitWorktreeAdmin.repair(location: location, worktreePath: path, trust: trust)
            } catch {
                log?.line("relink skipped: \(HostGitRefusal.shownName(path, limit: 400)): \(String(reflecting: error))")
                skipped.append(path)
            }
        }
        return skipped
    }
}
