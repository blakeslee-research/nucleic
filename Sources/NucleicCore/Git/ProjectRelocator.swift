import Foundation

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

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    // MARK: - Path math (pure)

    /// Prefix-swap `path` from under `oldRoot` to `newRoot`, comparing canonical
    /// (symlink-resolved) forms. Returns `newRoot` when `path` *is* the root, and the
    /// original `path` unchanged when it isn't under `oldRoot` at all — e.g. a custom
    /// `worktreeBase` or a git worktree living outside the moved tree, which doesn't move.
    public static func rewrite(path: String, oldRoot: String, newRoot: String) -> String {
        let canonOld = GitWorktreeManager.canonical(oldRoot)
        let canonPath = GitWorktreeManager.canonical(path)
        if canonPath == canonOld { return newRoot }
        let prefix = canonOld + "/"
        guard canonPath.hasPrefix(prefix) else { return path }
        let suffix = String(canonPath.dropFirst(prefix.count))
        return (newRoot as NSString).appendingPathComponent(suffix)
    }

    // MARK: - iCloud preparation

    /// Make `root` safe to move off iCloud: force every undownloaded placeholder to
    /// materialize (a plain copy of a `*.icloud` stub would relocate an empty
    /// placeholder, not the file), then drop any unresolved iCloud conflict copies,
    /// keeping the current version. A no-op on a non-ubiquitous tree.
    /// `progress` (0...1) is called only when the backlog actually shrinks (so a caller can
    /// use it as a true progress/heartbeat signal, not just "the loop is spinning"), and the
    /// whole thing bails promptly when the enclosing `Task` is cancelled.
    public func prepareICloud(at root: String, progress: (@Sendable (Double) -> Void)? = nil) async {
        await downloadPlaceholders(at: root, progress: progress)
        if Task.isCancelled { return }
        resolveConflicts(at: root)
    }

    /// Force-download iCloud placeholder stubs under `root`, polling until none remain
    /// (bounded, so a stuck download can't hang the move forever). Reports the fraction of
    /// the initial backlog that has materialized — **only when it advances**, so the caller's
    /// heartbeat reflects real download progress (a download that stops shrinking goes quiet,
    /// which is what lets the UI flag it as stalled). Returns at once if the `Task` is cancelled.
    private func downloadPlaceholders(at root: String, progress: (@Sendable (Double) -> Void)? = nil) async {
        let fm = FileManager.default
        var attempts = 0
        var initialCount: Int?
        var lastReported = -1.0
        while attempts < 120 {  // ~60s ceiling
            if Task.isCancelled { return }
            let pending = Self.placeholderRealURLs(under: root)
            let total = initialCount ?? pending.count
            initialCount = total
            if pending.isEmpty {
                if lastReported < 1 { progress?(1) }
                return
            }
            let frac = total > 0 ? Double(total - pending.count) / Double(total) : 0
            if frac > lastReported { progress?(frac); lastReported = frac }
            for url in pending { try? fm.startDownloadingUbiquitousItem(at: url) }
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }  // cancelled
            attempts += 1
        }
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
    private func resolveConflicts(at root: String) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil) else { return }
        for case let url as URL in enumerator {
            guard let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url),
                  !conflicts.isEmpty else { continue }
            for version in conflicts { version.isResolved = true }
            try? NSFileVersion.removeOtherVersionsOfItem(at: url)
        }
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
    /// paths. `git worktree repair <new-paths…>` rewrites both directions; passing the new
    /// worktree locations lets it match moved worktrees up. Worktrees that didn't move
    /// (outside the tree) are still repaired so their link to the relocated common dir
    /// is fixed.
    public func repairGit(newRoot: String, worktreePaths: [String]) async throws {
        try await git.checked(["worktree", "repair"] + worktreePaths, in: newRoot)
        _ = try? await git.run(["worktree", "prune"], in: newRoot)
    }

    /// Confirm the relocated repo is healthy: it's a git repo, and every expected worktree
    /// is linked and usable. Throws on the first failure so the caller can roll back.
    public func verify(newRoot: String, worktreePaths: [String]) async throws {
        _ = try await git.checked(["rev-parse", "--show-toplevel"], in: newRoot)
        guard !worktreePaths.isEmpty else { return }
        let listing = try await git.checked(["worktree", "list", "--porcelain"], in: newRoot)
        let linked = GitWorktreeManager.parseWorktreeList(
            listing, excluding: GitWorktreeManager.canonical(newRoot))
        for path in worktreePaths {
            let canon = GitWorktreeManager.canonical(path)
            guard linked.contains(canon) else {
                throw GitError.commandFailed(
                    command: "git worktree verify",
                    status: 1, stderr: "worktree not linked after move: \(path)")
            }
            _ = try await git.checked(["status", "--porcelain"], in: path)
        }
    }

    /// The repo's currently linked worktree paths (excluding the main checkout), canonical.
    /// Read from the still-valid source before the move so we know exactly which worktrees
    /// to remap — authoritative regardless of what the metadata DB believes.
    public func linkedWorktrees(in root: String) async throws -> [String] {
        let listing = try await git.checked(["worktree", "list", "--porcelain"], in: root)
        return GitWorktreeManager.parseWorktreeList(
            listing, excluding: GitWorktreeManager.canonical(root)).sorted()
    }

    /// Remove a directory tree — used to delete the iCloud source once the new copy is
    /// live, and to clean up a partial copy after a failed move.
    public func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: URL(fileURLWithPath: path))
    }
}
