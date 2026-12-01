import Foundation
import HydrangeaCore
import HydrangeaProtocol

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
        await attach(LaneFolder(root: lane, checkout: repo, nodeRoot: nil), repo: repo, base: base, name: name)
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `attach` on a lane folder reached from its anchor with no link followed
    /// (`LaneFolder`, the replica's own walk). A folder that is not so reached is left alone: false, nothing created,
    /// moved or removed (the node reports it). Every change of the lane's folder and of the scratch folder beside it
    /// goes through descriptors of that walk: the scratch folder made with `mkdirat`, the lane's old `.git` removed by
    /// the gate's no-follow removal, the new `.git` moved in by `renameat`, the scratch removed the same way. Git is
    /// told one path, the scratch worktree's (`<lanes base>/.lane-attach-<uuid>/lane-<name>`), which it creates (by
    /// path: a link swapped in at the base between the check and git's own `mkdir` is the remaining window, and git
    /// creates there, it never deletes).
    @discardableResult
    package func attach(_ folder: LaneFolder, repo: String, base: String, name: String) async -> Bool {
        guard folder.refusal == nil else { return false }
        let lane = folder.root
        if Self.isAttached(folder) { return await moveHead(lane, to: base) }
        guard await hasCommit(base, in: repo) else { return false }
        guard let scratchParent = folder.sibling(".lane-attach-\(UUID().uuidString)"),
            let scratchFolder = scratchParent.child("lane-\(name)"),
            (try? scratchParent.create()) != nil
        else { return false }
        defer { try? scratchParent.remove() }
        let scratch = scratchFolder.root
        guard let added = try? await git.run(
            ["worktree", "add", "--no-checkout", "--detach", scratch.path, base],
            in: repo, timeout: 120),
            added.ok,
            let linkData = scratchFolder.read(".git"),
            let admin = Self.adminDirectory(fromLink: String(decoding: linkData, as: UTF8.self))
        else { return false }
        let laneLink = lane.appendingPathComponent(".git")
        var placed = (try? folder.create()) != nil
        if placed, (try? folder.entryKind(".git")) != nil {
            // What stands at the lane's `.git` goes as itself (a link unlinked, a directory emptied through its own
            // descriptor), as `removeItem` removed it before, never through a link.
            placed = (try? folder.removeEntry(".git")) != nil
        }
        if placed { placed = (try? folder.moveEntry(".git", from: scratchFolder, named: ".git")) != nil }
        guard placed, Self.pointAdmin(admin, at: laneLink) else {
            // The entry just added goes once its scratch path is gone (the prune's own condition).
            try? scratchParent.remove()
            if let parts = Self.adminParts(admin) {
                _ = try? HostGitSDKWorktreeAdmin.prune(
                    commonDirectory: parts.common, path: scratch.path, profileRoot: nil)
            }
            return false
        }
        // The index starts empty under --no-checkout: fill it from the base, files untouched.
        return await moveHead(lane, to: base)
    }

    /// Whether the folder's `.git` is there and not a directory (`isAttached`), looked at without following a link.
    package static func isAttached(_ folder: LaneFolder) -> Bool {
        guard let kind = try? folder.entryKind(".git") else { return false }
        return kind != .directory
    }

    /// Moves an attached lane's HEAD (and index) to `base`, leaving the files. False when the
    /// commit is missing or the lane is not attached.
    ///
    /// H3 (review MF3): the reset runs on a package-owned copy of the lane's index (read without following a link),
    /// which is then installed by git's lock protocol relative to a descriptor of the lane's git directory: a link an
    /// agent put at `<T>/index` is replaced, never written through. HEAD and its reflog move in the git directory as
    /// before, under the runner's step 5b check.
    @discardableResult
    public func moveHead(_ lane: URL, to base: String) async -> Bool {
        guard Self.isAttached(lane),
            case .success(let found?) = HostGitHardening.location(cwd: lane.path, args: ["reset"]),
            let scratch = HostGitSDKProfile.scratchIndexPath(gitDirectory: found.gitDirectory, purpose: "convergence")
        else { return false }
        defer {
            try? FileManager.default.removeItem(atPath: scratch)
            try? FileManager.default.removeItem(atPath: scratch + ".lock")
        }
        switch Self.readOwnIndex(gitDirectory: found.gitDirectory) {
        case .refused: return false
        case .absent: break
        case .data(let bytes):
            guard FileManager.default.createFile(atPath: scratch, contents: bytes, attributes: [.posixPermissions: 0o600])
            else { return false }
        }
        let env = ["GIT_INDEX_FILE": scratch]
        var moved = false
        if let result = try? await git.run(
            ["reset", "-q", "--mixed", "--no-refresh", base], in: lane.path, env: env, timeout: 120), result.ok
        {
            moved = true
        } else if let retry = try? await git.run(   // Older git without --no-refresh.
            ["reset", "-q", "--mixed", base], in: lane.path, env: env, timeout: 120)
        {
            moved = retry.ok || retry.status == 1
        }
        guard moved, let bytes = FileManager.default.contents(atPath: scratch) else { return false }
        return Self.installOwnIndex(bytes, gitDirectory: found.gitDirectory)
    }

    private enum OwnIndexRead {
        case absent
        case refused
        case data(Data)
    }

    /// `<T>/index`, read relative to a descriptor of `T` without following a link or blocking (regular files only).
    private static func readOwnIndex(gitDirectory: String) -> OwnIndexRead {
        #if os(Windows)
        guard let data = FileManager.default.contents(atPath: gitDirectory + "/index") else { return .absent }
        return .data(data)
        #else
        let directory = open(gitDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return .refused }
        defer { _ = close(directory) }
        let file = openat(directory, "index", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return errno == ENOENT ? .absent : .refused }
        defer { _ = close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { return .refused }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = read(file, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return .refused }
            if count == 0 { return .data(data) }
            data.append(buffer, count: count)
        }
        #endif
    }

    /// git's lock protocol for `<T>/index`, relative to a descriptor of `T`: `index.lock` created
    /// `O_EXCL | O_NOFOLLOW`, written, `fsync`ed, `renameat` onto `index`. False when the lock is held or a step fails.
    private static func installOwnIndex(_ data: Data, gitDirectory: String) -> Bool {
        #if os(Windows)
        return (try? data.write(to: URL(fileURLWithPath: gitDirectory + "/index"), options: .atomic)) != nil
        #else
        let directory = open(gitDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { _ = close(directory) }
        // The app's rule since int-4a P2 (h3-sdk-fix-4-p2): a new `index` is 0666 under the process's umask, as git
        // creates `index.lock`; one that REPLACES a regular `index` takes that file's permission bits (`& 0o777`, read
        // without following a link), set with `fchmod` on the lock's descriptor before the rename, so a group-shared
        // repository keeps its group bits (git's `adjust_shared_perm` gave them).
        var replaced = stat()
        let replacedMode: mode_t? = fstatat(directory, "index", &replaced, AT_SYMLINK_NOFOLLOW) == 0
            && (replaced.st_mode & S_IFMT) == S_IFREG ? replaced.st_mode & 0o777 : nil
        let lock = openat(directory, "index.lock", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard lock >= 0 else { return false }
        if let replacedMode, fchmod(lock, replacedMode) != 0 {
            _ = close(lock)
            _ = unlinkat(directory, "index.lock", 0)
            return false
        }
        let bytes = [UInt8](data)
        var written = 0
        var ok = true
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { write(lock, $0.baseAddress! + written, bytes.count - written) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                ok = false
                break
            }
            written += count
        }
        ok = ok && fsync(lock) == 0
        _ = close(lock)
        guard ok, renameat(directory, "index.lock", directory, "index") == 0 else {
            _ = unlinkat(directory, "index.lock", 0)
            return false
        }
        return true
        #endif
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
        try move(
            LaneFolder(root: lane, checkout: nil, nodeRoot: nil), to: LaneFolder(root: destination, checkout: nil, nodeRoot: nil),
            beforeRepoint: beforeRepoint)
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `move` between two lane folders each reached from its anchor with no
    /// link followed. Either one not so reached: `LaneFolderRefusal`, nothing moved. The move is one `renameat`
    /// between the two parents' descriptors (the destination's missing folders made with `mkdirat`); across volumes
    /// (`EXDEV`) a copy by path and the source's removal through descriptors, both after the reachability is asked
    /// again.
    package func move(_ source: LaneFolder, to target: LaneFolder, beforeRepoint: () -> Void = {}) throws {
        if let refusal = source.refusal ?? target.refusal { throw LaneFolderRefusal(refusal) }
        let lane = source.root
        let destination = target.root
        let fm = FileManager.default
        guard (try? target.kind()) == nil else {
            throw LaneWorktreeError.destinationExists(destination.path)
        }
        // Review MF5: only the lane's own entry (its `gitdir` names `<lane>/.git`); `move` has no recorded repository.
        let parts = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: nil)
        var heldLock = false
        if let parts {
            // False when `locked` exists already (a mirror's lock keeps its reason) or the entry is not registered.
            heldLock = HostGitSDKWorktreeAdmin.createLockedFile(
                commonDirectory: parts.commonDirectory, named: parts.name,
                contents: Data("\(Self.movingLockReason)\n".utf8))
        }
        defer {
            if heldLock, let parts {
                _ = HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: parts.commonDirectory, named: parts.name)
            }
        }
        do {
            try source.move(to: target)
        } catch let failure as LaneFileError where failure.code == EXDEV {
            if let refusal = source.refusal ?? target.refusal { throw LaneFolderRefusal(refusal) }
            try fm.copyItem(at: lane, to: destination)
            try source.remove()
        } catch let failure as LaneFileError where failure.code == EEXIST {
            throw LaneWorktreeError.destinationExists(destination.path)
        }
        beforeRepoint()
        if let parts {
            _ = HostGitSDKWorktreeAdmin.writeGitdir(
                commonDirectory: parts.commonDirectory, named: parts.name,
                pointingAt: destination.appendingPathComponent(".git").standardizedFileURL.path)
        }
        // Not the lane's own entry (review MF5): another worktree's `gitdir` is never rewritten.
    }

    /// What `move` writes in the lock it holds across its rename.
    public static let movingLockReason = "nucleic: lane moving"

    /// Clears the lock a move holds across its rename (`move`) when a crash left it behind: the
    /// move is finished first (the administrative `gitdir` names the lane where it is now), then
    /// the lock goes. Any other lock stays. True when one was cleared; no git runs.
    @discardableResult
    public static func clearMovingLock(_ lane: URL) -> Bool {
        clearMovingLock(LaneFolder(root: lane, checkout: nil, nodeRoot: nil))
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `clearMovingLock` for a lane folder reached from its anchor with no link
    /// followed; one that is not is left alone (false). Its `.git` is read through the folder's descriptors.
    @discardableResult
    package static func clearMovingLock(_ folder: LaneFolder) -> Bool {
        let lane = folder.root
        guard folder.refusal == nil, let admin = adminDirectory(of: folder), lockReason(admin: admin) == movingLockReason
        else {
            return false
        }
        _ = pointAdmin(admin, at: lane.appendingPathComponent(".git"))
        if let parts = adminParts(admin) {
            _ = HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: parts.common, named: parts.name)
        }
        return true
    }

    /// Removes a lane: unlocked, by its link and by its path (`dropStaleEntries`, which also
    /// drops every other administrative entry naming the path), then `git worktree remove
    /// --force` when attached, then the directory, and only then `git worktree prune`. A lock
    /// that landed meanwhile (git run for the lane by another task) goes too, before the prune,
    /// which would skip a locked entry.
    public func remove(_ lane: URL, repo: String?) async {
        _ = await remove(LaneFolder(root: lane, checkout: repo, nodeRoot: nil), repo: repo)
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `remove` of a lane folder reached from its anchor with no link followed
    /// (`LaneFolder`, the replica's own walk). A folder that is not so reached is LEFT ALONE: nothing is unlocked,
    /// deregistered or removed, and the readable reason is returned for the caller to report. Nil otherwise.
    ///
    /// `git worktree remove --force <lane>` is no longer run: git resolves the path it is given (`realpath`) to find
    /// the registered worktree and then deletes that directory recursively BY PATH, so a link swapped in at any folder
    /// above the lane (`.lanes -> /Users/u`) made git delete the link's target. Instead: the lane's own registry entry
    /// is unlocked and removed by the package's descriptor-based administration (`HostGitSDKWorktreeAdmin`), and the
    /// folder is removed through descriptors of the walk (`LaneFolder.remove`: a link unlinked as itself, nothing on
    /// another volume entered), then the registry is pruned of every entry still naming the path. The only git run is
    /// `git worktree unlock <lane>` (in `dropStaleEntries`), which touches administrative files only.
    /// h3-sdk-fix-5-q1: a removal that fails for any other reason returns its text too (non-nil is "not removed").
    @discardableResult
    package func remove(_ folder: LaneFolder, repo: String?) async -> String? {
        if let refusal = folder.refusal { return refusal }
        let lane = folder.root
        let admin = Self.adminDirectory(of: folder)
        // Review MF5: the lane's own entry of `repo`'s registry only (nil `repo`: a lane with no recorded repository).
        let parts = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: repo)
            .map { (common: $0.commonDirectory, name: $0.name) }
        if let parts {
            _ = HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: parts.common, named: parts.name)
        }
        if let repo { await dropStaleEntries(at: lane, repo: repo, keeping: admin) }
        do {
            try folder.remove()
        } catch let refused as LaneFolderRefusal {
            return refused.description
        } catch let missing as LaneFileError
            where missing.operation == "open" && (missing.code == ENOENT || missing.code == ENOTDIR)
        {
            // The walk to the folder's parent met a missing folder (or a file): the lane's folder is not there, which
            // is what a removal wants; its registry is cleared below, as before (a mirror whose tree went asks exactly
            // that). A failure of the removal itself is `operation == "remove"` and falls to the case below.
        } catch {
            // A link swapped in on the way since the check (`LaneRootRefusal`): nothing was removed.
            if let refusal = folder.refusal { return refusal }
            // h3-sdk-fix-5-q1 (review sdk-2, S5): any other failure (`EXDEV` from a volume mounted inside, `EACCES`,
            // a folder deeper than the removal goes) is a failure too: the folder (or what is left of it) is still
            // there, so its registry entry stays and nothing is pruned; the caller reports the text. It used to fall
            // through to "removed", deregister the entry and prune while the folder stood.
            return "the lane's folder could not be removed: "
                + HydrangeaPathBytes.printable("\(error)", limit: 240)
        }
        if let parts {
            // The lane's own entry, deregistered by descriptors (what `git worktree remove` did to it).
            try? HostGitSDKWorktreeAdmin.removeAdminDirectory(
                commonDirectory: parts.common, named: parts.name, profileRoot: nil)
        }
        if repo != nil, let parts {
            _ = try? HostGitSDKWorktreeAdmin.prune(commonDirectory: parts.common, path: lane.path, profileRoot: nil)
        } else if admin != nil, let repo {
            // No entry of its own to name (an agent-written `.git`): whatever of `repo`'s registry still names the path.
            await dropStaleEntries(at: lane, repo: repo)
        }
        return nil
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
            if let parts = Self.adminParts(admin) {
                try? HostGitSDKWorktreeAdmin.removeAdminDirectory(
                    commonDirectory: parts.common, named: parts.name, profileRoot: nil)
            }
        }
    }

    /// Makes an attached lane a plain directory, its files untouched (B9: a mirror's tree moved
    /// aside whole): its administrative entry goes, lock and all, but only when that is an entry
    /// git keeps (`isRegistryEntry`; a link naming any other directory leaves it alone), then its
    /// `.git` link, then `git worktree prune`.
    public func unlink(_ lane: URL, repo: String?) async {
        _ = await unlink(LaneFolder(root: lane, checkout: repo, nodeRoot: nil), repo: repo)
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `unlink` of a lane folder reached from its anchor with no link followed;
    /// one that is not is left alone and its reason returned. The `.git` goes through the folder's descriptors (as
    /// itself: a link unlinked, a directory emptied through its own descriptor), never by path.
    @discardableResult
    package func unlink(_ folder: LaneFolder, repo: String?) async -> String? {
        if let refusal = folder.refusal { return refusal }
        let lane = folder.root
        guard Self.isAttached(folder) else { return nil }
        // Review MF5: the lane's own entry of `repo`'s registry only (its `gitdir` names `<lane>/.git`).
        let parts = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: repo)
            .map { (common: $0.commonDirectory, name: $0.name) }
        if let parts {
            try? HostGitSDKWorktreeAdmin.removeAdminDirectory(
                commonDirectory: parts.common, named: parts.name, profileRoot: nil)
        }
        try? folder.removeEntry(".git")
        if repo != nil, let parts {
            _ = try? HostGitSDKWorktreeAdmin.prune(commonDirectory: parts.common, path: lane.path, profileRoot: nil)
        }
        return nil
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
        if Self.adminDirectory(of: lane) != nil {
            // Review MF5: only the lane's own entry of `repo`'s registry is unlocked, never another worktree's.
            if let parts = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: repo) {
                _ = HostGitSDKWorktreeAdmin.removeLockedFile(commonDirectory: parts.commonDirectory, named: parts.name)
            }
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

    /// h3-sdk-fix-4-p1: `adminDirectory(of:)` with the lane's `.git` read through the folder's descriptors (a regular
    /// file only, never through a link), never by path.
    static func adminDirectory(of folder: LaneFolder) -> URL? {
        guard isAttached(folder), let data = folder.read(".git") else { return nil }
        return adminDirectory(fromLink: String(decoding: data, as: UTF8.self))
    }

    /// The reason in `<admin>/locked` (the repository's administrative entry, not the lane), or nil.
    static func lockReason(admin: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: admin.appendingPathComponent("locked").path) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func adminDirectory(fromLink text: String) -> URL? {
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private static func pointAdmin(_ admin: URL, at link: URL) -> Bool {
        guard let parts = adminParts(admin) else { return false }
        return HostGitSDKWorktreeAdmin.writeGitdir(
            commonDirectory: parts.common, named: parts.name, pointingAt: link.standardizedFileURL.path)
    }

    /// The common directory and the name of an admin directory a lane's `.git` names, lexically: nil unless its parent
    /// folder is `worktrees`. Links above the common directory are resolved with `realpath(3)`, as the SDK's walk
    /// resolves them (Foundation's `resolvingSymlinksInPath` gives `/var` for `/private/var` on macOS, which the
    /// structural rule refuses); the common directory itself and everything below it are `HostGitSDKWorktreeAdmin`'s to
    /// check. Internal: `HydrangeaLaneAdoption.detach` derives its entry the same way (review S11).
    static func adminParts(_ admin: URL) -> (common: String, name: String)? {
        let entry = admin.standardizedFileURL
        let registry = entry.deletingLastPathComponent()
        guard registry.lastPathComponent == "worktrees" else { return nil }
        let common = registry.deletingLastPathComponent()
        let parentPath = common.deletingLastPathComponent().path
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let parent = realpath(parentPath, &resolved).map { String(cString: $0) } ?? canonicalPath(parentPath)
        return ((parent as NSString).appendingPathComponent(common.lastPathComponent), entry.lastPathComponent)
    }
}

public enum LaneWorktreeError: Error, Sendable, Equatable {
    case destinationExists(String)
}
