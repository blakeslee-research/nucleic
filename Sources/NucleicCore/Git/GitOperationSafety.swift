import Foundation
import HydrangeaCore

/// Fail-closed preconditions for Git operations that mutate a checkout Nucleic does not own
/// outright: autoship's integration into the user's target checkout (D8), promotion (D9), and
/// worktree reclaim (D12). `docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` §3.
///
/// It supplements ``HydrangeaGitWorktreeStateProbe`` (plain file reads, cheap enough for the hot
/// reconcile path) rather than replacing it: the probe answers "is an operation marker present?"
/// and reports *settled* when it cannot read the Git directory at all, which is the right answer
/// for lock release but the wrong one before a destructive step. Here an unreadable state is a
/// blocker, the linked worktree's own Git directory is resolved through `git` itself, and the
/// states the marker files miss — unmerged index entries, a sequencer left by a multi-commit
/// cherry-pick/revert, a staged `merge --squash` (which sets no `MERGE_HEAD`) — are blockers too.
public enum GitOperationSafety {
    /// Where one checkout's Git state lives, as `git` itself resolves it. Paths are canonical
    /// (symlinks resolved, standardized) so two spellings of one checkout compare equal.
    public struct CheckoutIdentity: Codable, Sendable, Equatable, Hashable {
        /// The working tree's top level.
        public var worktreePath: String
        /// This checkout's own Git directory: `.git` for a main checkout, `.git/worktrees/<n>`
        /// for a linked one. In-progress operation state lives here.
        public var gitDir: String
        /// The shared repository directory (objects, refs, config).
        public var commonDir: String

        public init(worktreePath: String, gitDir: String, commonDir: String) {
            self.worktreePath = worktreePath
            self.gitDir = gitDir
            self.commonDir = commonDir
        }
    }

    /// Why a checkout is not safe to mutate.
    public enum Blocker: Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
        /// Git state could not be read (not a repository, an unreadable `.git`, a failing
        /// `git` invocation). Never treated as settled.
        case unreadable(String)
        /// A rebase/merge/cherry-pick/revert/bisect is in flight.
        case operationInProgress(String)
        /// `.git/sequencer` exists: a multi-commit cherry-pick or revert stopped part-way.
        case sequencerInProgress
        /// The index carries unmerged (conflicted) entries.
        case unmergedEntries([String])
        /// A `merge --squash` was staged but not committed (`SQUASH_MSG`, no `MERGE_HEAD`).
        case squashPending
        /// A journaled Nucleic operation on this checkout has not settled.
        case pendingRecovery(operationID: String)

        public var description: String {
            switch self {
            case .unreadable(let why): return "git state unreadable (\(why))"
            case .operationInProgress(let op): return "a \(op) is in progress"
            case .sequencerInProgress: return "a cherry-pick/revert sequence is in progress"
            case .unmergedEntries(let paths):
                return "unmerged entries: \(paths.prefix(5).joined(separator: ", "))"
                    + (paths.count > 5 ? " (+\(paths.count - 5) more)" : "")
            case .squashPending: return "a squash merge is staged but not committed"
            case .pendingRecovery(let op): return "interrupted operation \(op) needs recovery"
            }
        }
    }

    /// One read of a checkout's Git state. `blockers` empty means settled.
    public struct Probe: Sendable, Equatable {
        public var identity: CheckoutIdentity?
        public var blockers: [Blocker]
        /// `HEAD`'s commit, nil when unborn or unreadable.
        public var headOID: String?
        /// The branch `HEAD` names, nil when detached.
        public var headBranch: String?
        /// `git status --porcelain` was empty (tracked and untracked; ignored files excluded).
        public var isClean: Bool
        /// `index.lock` exists: another git is writing, or one died holding it. Reported, not a
        /// blocker by itself — a concurrent read-only `git status` takes it briefly too — but a
        /// caller about to rewrite the index should treat it as one.
        public var indexLocked: Bool
        /// `MERGE_HEAD`'s commit when present.
        public var mergeHead: String?

        public var isSettled: Bool { blockers.isEmpty }
    }

    /// Thrown by ``requireSettled(_:git:)``.
    public struct UnsafeCheckout: Error, Sendable, Equatable, CustomStringConvertible {
        public var path: String
        public var blockers: [Blocker]
        public var description: String {
            "refusing to modify \(path): " + blockers.map(\.description).joined(separator: "; ")
        }
    }

    /// Canonical spelling of a path: symlinks resolved (`/var` vs `/private/var`), standardized.
    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolve `path`'s checkout identity through `git rev-parse`, or nil when git cannot.
    public static func identity(of path: String, git: GitRunner) async -> CheckoutIdentity? {
        guard let result = try? await git.run(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir",
             "--git-common-dir"], in: path),
            result.ok
        else { return nil }
        let lines = result.stdout.split(separator: "\n").map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard lines.count == 3, lines.allSatisfy({ !$0.isEmpty }) else { return nil }
        return CheckoutIdentity(
            worktreePath: canonicalPath(lines[0]), gitDir: canonicalPath(lines[1]),
            commonDir: canonicalPath(lines[2]))
    }

    /// Read `path`'s Git state. Every read that fails becomes an `.unreadable` blocker.
    public static func probe(_ path: String, git: GitRunner) async -> Probe {
        var probe = Probe(
            identity: nil, blockers: [], headOID: nil, headBranch: nil, isClean: false,
            indexLocked: false, mergeHead: nil)
        guard FileManager.default.fileExists(atPath: path) else {
            probe.blockers = [.unreadable("\(path) does not exist")]
            return probe
        }
        guard let identity = await identity(of: path, git: git) else {
            probe.blockers = [.unreadable("git rev-parse failed in \(path)")]
            return probe
        }
        probe.identity = identity
        let fm = FileManager.default
        // The file probe must agree with git about where this checkout's state lives; a
        // disagreement (a stale `gitdir:` pointer, a moved worktree) is not a state to act on.
        if let fileGitDir = HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree: identity.worktreePath),
            canonicalPath(fileGitDir) != identity.gitDir {
            probe.blockers.append(.unreadable("gitdir pointer disagrees with git"))
        }
        guard fm.isReadableFile(atPath: (identity.gitDir as NSString).appendingPathComponent("HEAD"))
        else {
            probe.blockers.append(.unreadable("HEAD unreadable"))
            return probe
        }
        if let op = HydrangeaGitWorktreeStateProbe.operationInProgress(atGitDirectory: identity.gitDir) {
            probe.blockers.append(.operationInProgress(op.rawValue))
        }
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: (identity.gitDir as NSString).appendingPathComponent(name))
        }
        if exists("sequencer") { probe.blockers.append(.sequencerInProgress) }
        if exists("SQUASH_MSG"), !exists("MERGE_HEAD") {
            // SQUASH_MSG alone can be stale (older builds aborted a conflicted squash with a hard
            // reset that left it behind); a squash is pending only while it has staged changes.
            let staged = try? await git.run(["diff", "--cached", "--quiet"], in: path)
            switch staged?.status {
            case 0?: break
            case 1?: probe.blockers.append(.squashPending)
            default: probe.blockers.append(.unreadable("git diff --cached failed"))
            }
        }
        probe.indexLocked = exists("index.lock")
        if let raw = try? String(
            contentsOfFile: (identity.gitDir as NSString).appendingPathComponent("MERGE_HEAD"),
            encoding: .utf8) {
            probe.mergeHead = raw.split(separator: "\n").first.map(String.init)
        }

        if let head = try? await git.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: path),
            head.ok {
            probe.headOID = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let branch = try? await git.run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: path),
            branch.ok {
            probe.headBranch = branch.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let unmerged = try? await git.run(["ls-files", "--unmerged", "-z"], in: path),
            unmerged.ok
        else {
            probe.blockers.append(.unreadable("git ls-files --unmerged failed"))
            return probe
        }
        let paths = Self.parseUnmerged(unmerged.stdout)
        if !paths.isEmpty { probe.blockers.append(.unmergedEntries(paths)) }
        guard let status = try? await git.run(
            ["status", "--porcelain", "--untracked-files=all"], in: path),
            status.ok
        else {
            probe.blockers.append(.unreadable("git status failed"))
            return probe
        }
        probe.isClean = status.stdout.isEmpty
        return probe
    }

    /// Throw ``UnsafeCheckout`` unless `path` is readable and has no operation in flight.
    @discardableResult
    public static func requireSettled(_ path: String, git: GitRunner) async throws -> Probe {
        let probe = await probe(path, git: git)
        guard probe.isSettled else {
            throw UnsafeCheckout(path: path, blockers: probe.blockers)
        }
        return probe
    }

    /// `ls-files --unmerged -z` records are `<mode> <oid> <stage>\t<path>\0`, one per stage.
    static func parseUnmerged(_ text: String) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for record in text.split(separator: "\0") {
            guard let tab = record.firstIndex(of: "\t") else { continue }
            let path = String(record[record.index(after: tab)...])
            if seen.insert(path).inserted { paths.append(path) }
        }
        return paths
    }
}

// MARK: - Registered worktrees whose directory is gone (D12)

extension GitOperationSafety {
    /// The administrative directory (`<common dir>/worktrees/<name>`) Git registered for the
    /// linked worktree at `path`, found from the registration's own `gitdir` pointer so it works
    /// when the working directory itself is missing. Nil when none is registered. Throws when the
    /// registry exists but cannot be read — the caller must not conclude "nothing registered".
    static func registeredAdminDirectory(forWorktree path: String, commonDir: String) throws -> String? {
        let fm = FileManager.default
        let registry = (commonDir as NSString).appendingPathComponent("worktrees")
        guard fm.fileExists(atPath: registry) else { return nil }
        var wanted = Set([path, canonicalPath(path)].map { ($0 as NSString).standardizingPath })
        wanted.insert(canonicalPathResolvingExistingPrefix(path))
        for name in try fm.contentsOfDirectory(atPath: registry).sorted() {
            let admin = (registry as NSString).appendingPathComponent(name)
            let pointer = (admin as NSString).appendingPathComponent("gitdir")
            guard let raw = try? String(contentsOfFile: pointer, encoding: .utf8) else { continue }
            let dotGit = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let worktree = (dotGit as NSString).deletingLastPathComponent
            if wanted.contains((worktree as NSString).standardizingPath)
                || wanted.contains(canonicalPath(worktree))
                || wanted.contains(canonicalPathResolvingExistingPrefix(worktree)) {
                return admin
            }
        }
        return nil
    }

    /// `path` with the symlinks of its longest existing prefix resolved by `realpath(3)` and the
    /// missing tail appended unchanged. A removed worktree directory cannot be canonicalised
    /// itself, so `URL.resolvingSymlinksInPath` leaves its parent spelled as given — `/var/...`
    /// where Git records `/private/var/...` on macOS (and, on that platform, strips `/private`
    /// from paths that do exist). Resolving only what exists, with the same call on both the
    /// caller's and Git's spelling, makes the two compare equal in either direction.
    static func canonicalPathResolvingExistingPrefix(_ path: String) -> String {
        let absolute = path.hasPrefix("/")
            ? path : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(path)
        var existing = (absolute as NSString).standardizingPath
        var tail: [String] = []
        while existing != "/" && !existing.isEmpty {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                var result = String(cString: resolved)
                for part in tail.reversed() {
                    result = (result as NSString).appendingPathComponent(part)
                }
                return result
            }
            tail.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
        return (absolute as NSString).standardizingPath
    }

    /// What an in-progress operation leaves in a worktree's administrative directory, readable
    /// without the working directory: the marker-file subset of ``probe(_:git:)``. A registration
    /// that carries any of them is not a disposable stale record — `git worktree prune` would
    /// discard that state along with it.
    static func adminStateBlockers(gitDir: String) -> [Blocker] {
        let fm = FileManager.default
        var blockers: [Blocker] = []
        if !fm.isReadableFile(atPath: (gitDir as NSString).appendingPathComponent("HEAD")) {
            blockers.append(.unreadable("HEAD unreadable in \(gitDir)"))
        }
        if let op = HydrangeaGitWorktreeStateProbe.operationInProgress(atGitDirectory: gitDir) {
            blockers.append(.operationInProgress(op.rawValue))
        }
        if fm.fileExists(atPath: (gitDir as NSString).appendingPathComponent("sequencer")) {
            blockers.append(.sequencerInProgress)
        }
        return blockers
    }
}
