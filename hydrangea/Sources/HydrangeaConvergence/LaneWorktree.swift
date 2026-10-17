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
///   same-filesystem limit); **remove** is `git worktree remove --force`.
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
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw LaneWorktreeError.destinationExists(destination.path)
        }
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if posixRename(lane.path, destination.path) != 0 {
            try fm.copyItem(at: lane, to: destination)
            try fm.removeItem(at: lane)
        }
        let link = destination.appendingPathComponent(".git")
        if Self.isAttached(destination),
            let text = try? String(contentsOf: link, encoding: .utf8),
            let admin = Self.adminDirectory(fromLink: text)
        {
            _ = Self.pointAdmin(admin, at: link)
        }
    }

    /// Removes a lane: `git worktree remove --force` when attached, else the directory.
    public func remove(_ lane: URL, repo: String?) async {
        if Self.isAttached(lane), let repo {
            _ = try? await git.run(["worktree", "remove", "--force", lane.path], in: repo, timeout: 120)
        }
        try? FileManager.default.removeItem(at: lane)
        if let repo { _ = try? await git.run(["worktree", "prune"], in: repo, timeout: 60) }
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
