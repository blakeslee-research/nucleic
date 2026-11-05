import Foundation
import HydrangeaCore

/// A follower's lane as a real git worktree of its own checkout of the project (B5 §3.4):
///
/// ```
/// <lane>                    the replica's tree
///   ├── .git                file → <repo>/.git/worktrees/lane-<name>
///   └── …files…             detached HEAD at the lane's base
/// ```
///
/// - **Attach.** The replica writes files before the lane's base is known, so the worktree is
///   attached to a directory that already holds them: `git worktree add --no-checkout --detach`
///   into a scratch directory, its `.git` link moved into the lane, and the administrative
///   `gitdir` pointed at the lane. Git never writes a file of the tree.
/// - **HEAD** follows the lane's `base(commit)` with `reset --mixed`: HEAD and the index move, the
///   files stay, so `git status` in the lane shows exactly its uncommitted state. A base whose
///   commit is not here yet is retried once history arrives.
/// - **Detached**, so phase 1 may fast-forward the session branch freely: it is never "checked out
///   elsewhere".
/// - **Move** is a rename plus the same `gitdir` rewrite (`git worktree move` without its
///   same-filesystem limit), locked across both; **remove** is `git worktree remove --force`.
/// - **Locked** (B9 mirrors, `lock`): `git worktree lock` keeps `prune` off the lane and says in
///   `git worktree list` what it is. Every removal unlocks first: a locked worktree survives one
///   `--force`, and once its directory is gone its locked administrative entry makes
///   `git worktree add` refuse the path.
public struct LaneWorktree: Sendable {
    public let git: GitRunner

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    /// Whether `lane` is already a linked worktree (its `.git` is a link file).
    public static func isAttached(_ lane: URL) -> Bool {
        var directory: ObjCBool = false
        let path = lane.appendingPathComponent(".git").path
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue
    }

    /// Whether `commit` is in `repo`'s object store.
    public func hasCommit(_ commit: String, in repo: String) async -> Bool {
        guard let result = try? await git.run(
            ["cat-file", "-e", commit + "^{commit}"], in: repo, timeout: 30)
        else { return false }
        return result.ok
    }

    /// HEAD of an attached lane, or nil.
    public func head(_ lane: URL) async -> String? {
        guard Self.isAttached(lane),
            let result = try? await git.run(
                ["rev-parse", "--verify", "-q", "HEAD"], in: lane.path, timeout: 30),
            result.ok
        else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// Makes `lane` a linked worktree of `repo` at `base`, leaving its files as they are. Returns
    /// false when `base` is not in `repo` yet or git refused; the lane stays a plain directory.
    @discardableResult
    public func attach(_ lane: URL, repo: String, base: String, name: String) async -> Bool {
        if Self.isAttached(lane) { return await moveHead(lane, to: base) }
        guard await hasCommit(base, in: repo) else { return false }
        let fm = FileManager.default
        let scratchParent = lane.deletingLastPathComponent()
            .appendingPathComponent(".lane-attach-\(UUID().uuidString)")
        let scratch = scratchParent.appendingPathComponent("lane-\(name)")
        defer { try? fm.removeItem(at: scratchParent) }
        try? fm.createDirectory(at: scratchParent, withIntermediateDirectories: true)
        guard let added = try? await git.run(
            ["worktree", "add", "--no-checkout", "--detach", scratch.path, base],
            in: repo, timeout: 120),
            added.ok,
            let link = try? String(contentsOf: scratch.appendingPathComponent(".git"), encoding: .utf8),
            let admin = Self.adminDirectory(fromLink: link)
        else { return false }
        try? fm.createDirectory(at: lane, withIntermediateDirectories: true)
        let laneLink = lane.appendingPathComponent(".git")
        try? fm.removeItem(at: laneLink)
        guard (try? fm.moveItem(at: scratch.appendingPathComponent(".git"), to: laneLink)) != nil,
            Self.pointAdmin(admin, at: laneLink)
        else {
            _ = try? await git.run(["worktree", "prune"], in: repo, timeout: 60)
            return false
        }
        // The index starts empty under --no-checkout: fill it from the base, files untouched.
        return await moveHead(lane, to: base)
    }

    /// Moves an attached lane's HEAD (and index) to `base`, leaving the files. False when the
    /// commit is missing or the lane is not attached.
    @discardableResult
    public func moveHead(_ lane: URL, to base: String) async -> Bool {
        guard Self.isAttached(lane) else { return false }
        guard let result = try? await git.run(
            ["reset", "-q", "--mixed", "--no-refresh", base], in: lane.path, timeout: 120)
        else { return false }
        if result.ok { return true }
        // Older git without --no-refresh.
        guard let retry = try? await git.run(
            ["reset", "-q", "--mixed", base], in: lane.path, timeout: 120)
        else { return false }
        return retry.ok || retry.status == 1
    }

    /// Moves a lane (attached or plain) to `destination`, keeping its git link valid. Rename
    /// first; across filesystems, a copy and a removal.
    public func move(_ lane: URL, to destination: URL) throws {
        try move(lane, to: destination, beforeRepoint: {})
    }

    /// `move`, with `beforeRepoint` run after the rename and before the `gitdir` rewrite: what a
    /// test does in that window.
    ///
    /// Until `gitdir` names the new place, the administrative entry names a directory that is
    /// gone, which any `git worktree prune` (another lane's removal, a `git gc`) drops, unlinking
    /// the lane. A prune skips a locked entry, so the lane is locked across the move; a lane
    /// locked already (a mirror's) keeps its lock and reason.
    func move(_ lane: URL, to destination: URL, beforeRepoint: () -> Void) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw LaneWorktreeError.destinationExists(destination.path)
        }
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let admin = Self.adminDirectory(of: lane)
        let lock = admin?.appendingPathComponent("locked")
        var heldLock = false
        if let lock, !fm.fileExists(atPath: lock.path) {
            heldLock = fm.createFile(atPath: lock.path, contents: Data("\(Self.movingLockReason)\n".utf8))
        }
        defer {
            if heldLock, let lock { try? fm.removeItem(at: lock) }
        }
        if posixRename(lane.path, destination.path) != 0 {
            try fm.copyItem(at: lane, to: destination)
            try fm.removeItem(at: lane)
        }
        beforeRepoint()
        if let admin { _ = Self.pointAdmin(admin, at: destination.appendingPathComponent(".git")) }
    }

    /// What `move` writes in the lock it holds across its rename.
    public static let movingLockReason = "nucleic: lane moving"

    /// Clears the lock a move holds across its rename (`move`) when a crash left it behind: the
    /// move is finished first (the administrative `gitdir` names the lane where it is now), then
    /// the lock goes. Any other lock stays. True when one was cleared; no git runs.
    @discardableResult
    public static func clearMovingLock(_ lane: URL) -> Bool {
        guard lockReason(lane) == movingLockReason, let admin = adminDirectory(of: lane) else {
            return false
        }
        _ = pointAdmin(admin, at: lane.appendingPathComponent(".git"))
        try? FileManager.default.removeItem(at: admin.appendingPathComponent("locked"))
        return true
    }

    /// Removes a lane: unlocked, by its link and by its path (`dropStaleEntries`, which also
    /// drops every other administrative entry naming the path), then `git worktree remove
    /// --force` when attached, then the directory, and only then `git worktree prune`. A lock
    /// that landed meanwhile (git run for the lane by another task) goes too, before the prune,
    /// which would skip a locked entry.
    public func remove(_ lane: URL, repo: String?) async {
        let admin = Self.adminDirectory(of: lane)
        if let admin { try? FileManager.default.removeItem(at: admin.appendingPathComponent("locked")) }
        if let repo { await dropStaleEntries(at: lane, repo: repo, keeping: admin) }
        if admin != nil, let repo {
            _ = try? await git.run(["worktree", "remove", "--force", lane.path], in: repo, timeout: 120)
        }
        try? FileManager.default.removeItem(at: lane)
        if let admin { try? FileManager.default.removeItem(at: admin.appendingPathComponent("locked")) }
        if let repo { _ = try? await git.run(["worktree", "prune"], in: repo, timeout: 60) }
    }

    /// Clears what other administrative entries leave at `lane`'s path: `git worktree unlock
    /// <path>`, then every entry of `repo` but `keeping` whose `gitdir` names `<lane>/.git` goes,
    /// lock and all. A lane removed while locked leaves one, as does a move a crash cut short, and
    /// `git worktree add` then refuses the path ("missing but locked") or a removal by the path
    /// acts on the wrong entry. Only direct children of `<common>/worktrees` are ever looked at.
    public func dropStaleEntries(at lane: URL, repo: String, keeping current: URL? = nil) async {
        // Exit 128 when there is nothing to unlock: "is not locked", "is not a working tree".
        _ = try? await git.run(["worktree", "unlock", lane.path], in: repo, timeout: 30)
        let kept = current.map { Self.canonicalPath($0.path) }
        for admin in Self.entries(naming: lane, repo: repo) where Self.canonicalPath(admin.path) != kept {
            try? FileManager.default.removeItem(at: admin)
        }
    }

    /// Makes an attached lane a plain directory, its files untouched (B9: a mirror's tree moved
    /// aside whole): its administrative entry goes, lock and all, but only when that is an entry
    /// git keeps (`isRegistryEntry`; a link naming any other directory leaves it alone), then its
    /// `.git` link, then `git worktree prune`.
    public func unlink(_ lane: URL, repo: String?) async {
        guard Self.isAttached(lane) else { return }
        if let admin = Self.adminDirectory(of: lane), Self.isRegistryEntry(admin, repo: repo) {
            try? FileManager.default.removeItem(at: admin)
        }
        try? FileManager.default.removeItem(at: lane.appendingPathComponent(".git"))
        if let repo { _ = try? await git.run(["worktree", "prune"], in: repo, timeout: 60) }
    }

    /// Whether `admin` is an administrative entry git keeps for a linked worktree: a direct child
    /// of `<common>/worktrees`, the common directory read from the entry's own `commondir` and,
    /// given `repo`, that repository's. Only such a directory is ever deleted as an entry.
    public static func isRegistryEntry(_ admin: URL, repo: String?) -> Bool {
        guard let text = try? String(
            contentsOf: admin.appendingPathComponent("commondir"), encoding: .utf8)
        else { return false }
        let named = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !named.isEmpty else { return false }
        let common = named.hasPrefix("/")
            ? URL(fileURLWithPath: named) : admin.appendingPathComponent(named)
        guard canonicalPath(admin.deletingLastPathComponent().path)
            == canonicalPath(common.appendingPathComponent("worktrees").path)
        else { return false }
        guard let repo else { return true }
        return commonDirectory(ofRepo: repo).map { canonicalPath($0.path) == canonicalPath(common.path) }
            ?? false
    }

    /// `repo`'s common git directory: its `.git` directory, or, for a checkout that is itself a
    /// linked worktree, the one its entry's `commondir` names. Nil when neither is there. No git
    /// runs.
    static func commonDirectory(ofRepo repo: String) -> URL? {
        let fm = FileManager.default
        let dotGit = URL(fileURLWithPath: repo).appendingPathComponent(".git")
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &directory) else { return nil }
        if directory.boolValue { return dotGit }
        guard let link = try? String(contentsOf: dotGit, encoding: .utf8),
            let admin = adminDirectory(fromLink: link),
            let text = try? String(contentsOf: admin.appendingPathComponent("commondir"), encoding: .utf8)
        else { return nil }
        let named = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !named.isEmpty else { return nil }
        return named.hasPrefix("/") ? URL(fileURLWithPath: named) : admin.appendingPathComponent(named)
    }

    /// The administrative entries of `repo` (direct children of `<common>/worktrees`) whose
    /// `gitdir` names `<lane>/.git`, however either path is spelled (`canonicalPath`).
    static func entries(naming lane: URL, repo: String) -> [URL] {
        guard let common = commonDirectory(ofRepo: repo) else { return [] }
        let registry = common.appendingPathComponent("worktrees", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: registry.path) else {
            return []
        }
        let target = canonicalPath(lane.appendingPathComponent(".git").path)
        return names.sorted().compactMap { name -> URL? in
            let admin = registry.appendingPathComponent(name, isDirectory: true)
            guard let text = try? String(
                contentsOf: admin.appendingPathComponent("gitdir"), encoding: .utf8)
            else { return nil }
            var named = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !named.isEmpty else { return nil }
            if !named.hasPrefix("/") { named = admin.appendingPathComponent(named).path }
            return canonicalPath(named) == target ? admin : nil
        }
    }

    /// `path` standardized with the symlinks of its longest existing prefix resolved, so a path
    /// that is gone compares with one git wrote through a symlinked parent (`/var` and
    /// `/private/var` on a Mac).
    static func canonicalPath(_ path: String) -> String {
        let fm = FileManager.default
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var missing: [String] = []
        while !fm.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in missing { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL.path
    }

    /// Locks an attached lane with `reason` (`git worktree lock --reason`). True when it is locked
    /// afterwards, an earlier lock included; false when it is not attached or git refused.
    @discardableResult
    public func lock(_ lane: URL, repo: String, reason: String) async -> Bool {
        guard Self.isAttached(lane) else { return false }
        if Self.isLocked(lane) { return true }
        _ = try? await git.run(
            ["worktree", "lock", "--reason", reason, lane.path], in: repo, timeout: 30)
        return Self.isLocked(lane)
    }

    /// Unlocks `lane`. An attached lane loses the administrative `locked` file its link names (all
    /// `git worktree unlock` does), with no git run; one whose directory is gone or holds no link
    /// is unlocked through git by its path, which finds a missing but registered worktree. True
    /// when no lock is left that this host can see.
    @discardableResult
    public func unlock(_ lane: URL, repo: String?) async -> Bool {
        if let admin = Self.adminDirectory(of: lane) {
            try? FileManager.default.removeItem(at: admin.appendingPathComponent("locked"))
            return !Self.isLocked(lane)
        }
        if let repo {
            // Exit 128 when there is nothing to unlock: "is not locked", "is not a working tree".
            _ = try? await git.run(["worktree", "unlock", lane.path], in: repo, timeout: 30)
        }
        return true
    }

    /// The reason `lane` is locked with ("" for a lock without one), or nil when it is not locked
    /// or not attached. Read from the administrative `locked` file; no git runs.
    public static func lockReason(_ lane: URL) -> String? {
        guard let admin = adminDirectory(of: lane),
            let data = FileManager.default.contents(
                atPath: admin.appendingPathComponent("locked").path)
        else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `lane` is a locked worktree (`lockReason`).
    public static func isLocked(_ lane: URL) -> Bool { lockReason(lane) != nil }

    /// The administrative directory an attached lane's `.git` link names, or nil.
    public static func adminDirectory(of lane: URL) -> URL? {
        guard isAttached(lane),
            let text = try? String(contentsOf: lane.appendingPathComponent(".git"), encoding: .utf8)
        else { return nil }
        return adminDirectory(fromLink: text)
    }

    static func adminDirectory(fromLink text: String) -> URL? {
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private static func pointAdmin(_ admin: URL, at link: URL) -> Bool {
        let gitdir = admin.appendingPathComponent("gitdir")
        return (try? Data((link.standardizedFileURL.path + "\n").utf8).write(to: gitdir, options: .atomic))
            != nil
    }
}

public enum LaneWorktreeError: Error, Sendable, Equatable {
    case destinationExists(String)
}
