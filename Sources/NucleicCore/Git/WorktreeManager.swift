import Foundation
import HydrangeaCore

// MARK: - Worktree value types (WORKTREE_MANAGER §7)

public struct Worktree: Sendable, Codable, Equatable {
    public let sessionID: SessionID
    public let path: String
    public let branch: String
    /// Diff anchor for the session's lifetime (WORKTREE_MANAGER §4).
    public let baseSHA: String
    public let createdAt: Date

    public init(sessionID: SessionID, path: String, branch: String, baseSHA: String, createdAt: Date) {
        self.sessionID = sessionID
        self.path = path
        self.branch = branch
        self.baseSHA = baseSHA
        self.createdAt = createdAt
    }
}

// DiffStat moved to NucleicProtocol/CoreIdentifiers.swift (shared with the iOS client).

public struct WorktreeStatus: Sendable, Codable, Equatable {
    public let isDirty: Bool
    public let ahead: Int
    public let behind: Int
    public let diffStat: DiffStat
    /// Non-empty ⇒ the worktree is mid-conflict (state `conflicted`).
    public let conflicts: [String]

    public init(isDirty: Bool, ahead: Int, behind: Int, diffStat: DiffStat, conflicts: [String]) {
        self.isDirty = isDirty
        self.ahead = ahead
        self.behind = behind
        self.diffStat = diffStat
        self.conflicts = conflicts
    }
}

public struct DiffOptions: Sendable {
    public var includeUntracked: Bool
    public init(includeUntracked: Bool = true) {
        self.includeUntracked = includeUntracked
    }
}

public struct FileDiff: Sendable, Codable, Equatable {
    public enum Status: String, Sendable, Codable {
        case added, modified, deleted, renamed, copied, untracked
    }
    public let path: String
    public let oldPath: String?
    public let status: Status
    public let added: Int
    public let removed: Int

    public init(path: String, oldPath: String?, status: Status, added: Int, removed: Int) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.added = added
        self.removed = removed
    }
}

public struct Diff: Sendable, Equatable {
    public let stat: DiffStat
    public let files: [FileDiff]
    /// Unified patch text (tracked-vs-base plus synthesized adds for untracked files).
    public let patch: String

    public init(stat: DiffStat, files: [FileDiff], patch: String) {
        self.stat = stat
        self.files = files
        self.patch = patch
    }
}

/// How to handle uncommitted work before integrating (WORKTREE_MANAGER §6.1).
public enum CommitOption: Sendable, Equatable {
    /// Stage all + commit a snapshot so the branch is clean. Default.
    case auto(message: String)
    /// Require a committed tree; refuse to proceed if dirty.
    case manual
    /// Leave as-is (only valid for discard).
    case none
}

public enum IntegrationStrategy: Sendable, Equatable {
    case merge
    case rebase
    case squash
}

public struct ConflictedPath: Sendable, Codable, Equatable {
    public let path: String
    public init(path: String) { self.path = path }
}

/// Outcome of update-on-grant (LOCKING §4.5). `conflicts` non-empty ⇒ a real merge conflict: the
/// merge was aborted and the worktree left intact, so the session pauses holding its lock. Otherwise
/// the merge was clean *or* refused on a dirty tree (the worktree may or may not have been
/// refreshed). `changedFiles` lists the requested files the parent moved relative to the worktree's
/// pre-merge `HEAD` — derived from a **commit-to-commit** diff, so it is reliable even when the
/// working-tree merge refused — and `diff` is the bounded, scoped patch for those files (empty when
/// there are none, or when the patch was too large to inline; the caller then instructs a re-read).
public struct ParentUpdate: Sendable, Equatable {
    public let conflicts: [ConflictedPath]
    public let changedFiles: [String]
    public let diff: String
    /// `path → parentRef-side blob sha` for each entry in `changedFiles` (`""` when the parent
    /// deleted it). The caller's re-ground memory keys on this: a re-issued edit against parent
    /// content the agent was already re-grounded on must not re-ground again, even when the lock
    /// was released and re-acquired in between (LOCKING §4.5 "at most once per file per session").
    public let changedBlobs: [String: String]
    public init(
        conflicts: [ConflictedPath], changedFiles: [String], diff: String,
        changedBlobs: [String: String] = [:]
    ) {
        self.conflicts = conflicts
        self.changedFiles = changedFiles
        self.diff = diff
        self.changedBlobs = changedBlobs
    }
    /// Nothing to surface — up to date, dirty-refused with no requested file moved, or worktree-less.
    public static let clean = ParentUpdate(conflicts: [], changedFiles: [], diff: "")
}

public enum IntegrationResult: Sendable, Equatable {
    case clean(mergedInto: GitRef, commit: String)
    case conflicted([ConflictedPath])
}

// MARK: - Pull requests (WORKTREE_MANAGER §6.3)

/// What to open a pull request with.
public struct PullRequestDraft: Sendable, Equatable {
    public var title: String
    public var body: String
    public var base: GitRef
    public var draft: Bool

    public init(title: String, body: String, base: GitRef, draft: Bool = false) {
        self.title = title
        self.body = body
        self.base = base
        self.draft = draft
    }
}

/// The PR `openPullRequest` opened — via the GitHub API when a token is configured (`number` and
/// `apiModel` populated from the structured response), or via `gh pr create` otherwise (`number`
/// best-effort parsed from the returned URL, `apiModel` nil — the CLI gives no structured body).
public struct OpenedPullRequest: Sendable, Equatable {
    public let url: URL
    /// `nil` only on the `gh`-CLI fallback, if the created URL's trailing path segment isn't a
    /// parseable PR number.
    public let number: Int?
    /// `nil` on the `gh`-CLI fallback (no structured API response to carry).
    public let apiModel: GitHubPullRequest?

    public init(url: URL, number: Int?, apiModel: GitHubPullRequest?) {
        self.url = url
        self.number = number
        self.apiModel = apiModel
    }
}

/// What `push` did with a session's branch — the push-mode counterpart of `IntegrationResult`.
public enum PushOutcome: Sendable, Equatable {
    /// The branch is now on the remote at `commit`, tracking `remote`/`branch`.
    case pushed(remote: String, branch: String, commit: String)
    /// The remote already had this exact tip; nothing was sent.
    case upToDate(remote: String, branch: String, commit: String)
    /// The remote refused the update — almost always a non-fast-forward, i.e. someone else moved
    /// the branch. Reported as-is; Nucleic never force-pushes on the user's behalf.
    case rejected(String)

    /// The remote/branch pair this outcome concerns, for labels and notes (nil when rejected
    /// before we knew them).
    public var upstream: String? {
        switch self {
        case .pushed(let remote, let branch, _), .upToDate(let remote, let branch, _):
            return "\(remote)/\(branch)"
        case .rejected:
            return nil
        }
    }
}

/// A divergence between the DB's expected worktrees and `git worktree list`
/// (WORKTREE_MANAGER §8).
public struct Orphan: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Present in git, not tracked by us — offer cleanup.
        case inGitNotDB
        /// Tracked by us, gone from git — stale record.
        case inDBNotGit
    }
    public let kind: Kind
    public let path: String?
    public let branch: String?

    public init(kind: Kind, path: String?, branch: String?) {
        self.kind = kind
        self.path = path
        self.branch = branch
    }
}

/// What `restore` had to do to put a reclaimed checkout back.
public enum RestoreOutcome: Sendable, Equatable {
    /// The checkout is present with the session's own branch — either it never went away, or
    /// its preserved branch (WIP commit and all) was checked back out. Nothing was lost.
    case restored
    /// The session's branch no longer existed — the branch-deleting cleanup policy
    /// (`AppStore.archivedWorktreeCleanupDeletesBranch`) removed it — so the worktree was
    /// re-created as a fresh branch at the session's base commit. The chat is workable again,
    /// but the commits it had are not in it.
    case recreatedFromBase
}

// MARK: - Protocol (Swift surface, WORKTREE_MANAGER §7)
//
// Deviates from the doc's signature in one way: methods that act on the *repo*
// rather than the worktree (`integrate`, `discard`, `openPullRequest`, `reconcile`) take
// the owning `Project` so the manager stays repo-agnostic and never has to guess
// the main checkout's path. `reconcile` also takes the DB's expected worktrees
// (the GRDB store is built later in M1).

public protocol WorktreeManaging: Sendable {
    /// `baseSHA`, when present, is an already-verified full object ID the new checkout must be
    /// based on exactly. It exists for materialized starts, where the ref name the content
    /// arrived under may have been preserved rather than moved, so resolving `base` would branch
    /// from the wrong commit.
    func create(
        for session: SessionID, in project: Project, base: GitRef, slug: String,
        baseSHA: String?
    ) async throws -> Worktree
    func status(of worktree: Worktree) async throws -> WorktreeStatus
    func diff(of worktree: Worktree, _ options: DiffOptions) async throws -> Diff
    func unmergedFiles(of worktree: Worktree, into target: GitRef) async throws -> [String]
    /// `unmergedFiles` minus what autoship would keep out of the branch (`ShipExclusion`): the
    /// "is there anything to ship?" footprint, so a stray `.env` or log doesn't re-ship forever.
    func shippableFiles(of worktree: Worktree, into target: GitRef) async throws -> [String]
    /// Blob shas for `paths` in `ref` (absent path ⇒ absent key) — the landed check's
    /// "did the parent move?" input (LOCKING §4.4).
    func blobSHAs(of worktree: Worktree, ref: GitRef, paths: [String]) async throws -> [String: String]
    /// A multi-step git operation in progress in `worktree` (rebase/merge/cherry-pick/revert),
    /// during which the working tree must not drive lock release.
    func operationInProgress(of worktree: Worktree) async throws -> String?
    func updateFromParent(_ worktree: Worktree, parentRef: GitRef, requestedFiles: [String]) async throws -> ParentUpdate
    func finalize(_ worktree: Worktree, commit: CommitOption, onCommit: (@Sendable () async -> Void)?) async throws
    /// Autoship's commit step: `finalize(.auto)`, except that files the branch would add to
    /// `target` which `ShipExclusion` rules out are left out of the index — staged or already
    /// committed by the agent — and stay on disk uncommitted. Returns the paths it kept out.
    @discardableResult
    func finalizeForShip(
        _ worktree: Worktree, against target: GitRef, message: String,
        onCommit: (@Sendable () async -> Void)?
    ) async throws -> [String]
    func integrate(_ worktree: Worktree, in project: Project, into target: GitRef, strategy: IntegrationStrategy, message: String?, onStash: (@Sendable () async -> Void)?, onSync: (@Sendable () async -> Void)?, onSigned: (@Sendable (String) async -> Void)?) async throws -> IntegrationResult
    func openPullRequest(_ worktree: Worktree, draft: PullRequestDraft, githubClient: GitHubAPIClient?) async throws -> OpenedPullRequest
    /// Publish `worktree.branch` to its default upstream — the push ship destination
    /// (`ShipDestination.push`). Merges nothing.
    func push(_ worktree: Worktree) async throws -> PushOutcome
    /// Whether this worktree holds work the remote doesn't have yet — the push-mode counterpart
    /// of the `unmergedFiles` footprint, and the gate that keeps a purely conversational turn
    /// from re-pushing an unchanged branch.
    func hasUnpushedWork(_ worktree: Worktree) async throws -> Bool
    func discard(_ worktree: Worktree, in project: Project, force: Bool) async throws
    func reconcile(_ project: Project, expected: [Worktree]) async throws -> [Orphan]
    /// Remove ignored, generated build/dependency output from an idle linked checkout while
    /// preserving tracked files, ordinary untracked work, and unrelated ignored files.
    func cleanBuildArtifacts(in worktree: Worktree) async throws
    /// Free the disk a worktree occupies. `deletingBranch` decides whether the session's branch
    /// goes with it: `false` (the default everywhere but the opt-in cleanup policy) keeps the
    /// branch so `restore` can bring the checkout back exactly; `true` deletes it too, which is
    /// irreversible.
    func reclaim(_ worktree: Worktree, in project: Project, deletingBranch: Bool) async throws
    @discardableResult
    func restore(_ worktree: Worktree, in project: Project) async throws -> RestoreOutcome

    // Session transfer (mesh P5) — serialized against create/discard on the same repo.
    /// Bundle `worktree.branch` for transfer to `url`, using whichever `haveSHAs` the destination
    /// already has as prerequisites (smaller bundle); no shared SHA ⇒ a prerequisite-free full bundle.
    func createTransferBundle(_ worktree: Worktree, in project: Project, haveSHAs: [String], to url: URL) async throws
    /// Import a transferred branch on the destination: verify the bundle, fetch its head into a
    /// local branch, then `git worktree add` at `destPath`. Returns the created worktree.
    func createFromTransfer(bundle: URL, branch: String, baseSHA: String, destPath: String, in project: Project) async throws -> Worktree
    /// Discard a transferred-away worktree + branch on the source after the transfer commits.
    func discardAfterTransfer(_ worktree: Worktree, in project: Project) async throws
    /// Which of `shas` the repo already has as objects (the destination's `haveSHAs` answer).
    func presentSHAs(_ shas: [String], in project: Project) async throws -> [String]
    /// Whether a local branch by `name` already exists (destination branch-collision check).
    func branchExists(_ name: String, in project: Project) async throws -> Bool
}

extension WorktreeManaging {
    /// The ordinary create: base the worktree on whatever `base` resolves to at this moment.
    /// Keeps every existing call site unchanged now that pinned bases exist.
    public func create(
        for session: SessionID, in project: Project, base: GitRef, slug: String
    ) async throws -> Worktree {
        try await create(for: session, in: project, base: base, slug: slug, baseSHA: nil)
    }
}

// MARK: - Implementation

/// Owns worktree lifecycle, diffing, and integration over the `git` CLI.
///
/// An `actor`, so all of its structural ops are serialized — satisfying
/// WORKTREE_MANAGER invariant #3 (structural git ops serialized per repo) with a
/// single global lock for M1's one-repo MVP. (M2 refines this to per-repo locks so
/// read-only `status`/`diff` across many repos run in parallel.)
public actor GitWorktreeManager: WorktreeManaging {
    private let git: GitRunner
    private let now: @Sendable () -> Date

    public init(git: GitRunner = GitRunner(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.git = git
        self.now = now
    }

    // MARK: create

    public func create(
        for session: SessionID, in project: Project, base: GitRef, slug rawSlug: String,
        baseSHA pinnedSHA: String?
    ) async throws -> Worktree {
        let root = project.rootPath
        let topLevel = try await git.run(["rev-parse", "--show-toplevel"], in: root)
        if !topLevel.ok {
            // The directory isn't a git repo yet (e.g. a brand-new project folder).
            // Rather than fail the session with `.notAGitRepo`, initialize one on the
            // chosen branch with an empty seed commit so there's a base to branch the
            // worktree from.
            try await initializeRepo(at: root, branch: base.value)
        }

        let baseSHA = try await resolveBase(base, pinnedSHA: pinnedSHA, in: root)

        let worktreeBase = project.resolvedWorktreeBase
        try FileManager.default.createDirectory(atPath: worktreeBase, withIntermediateDirectories: true)
        // The default base lives inside the repo under `.nucleic/`; exclude it locally so
        // the user's primary checkout never reports the worktrees as untracked.
        try? await excludeNucleicDir(inRepoRoot: root, worktreeBase: worktreeBase)

        let (path, branch) = try await allocate(slug: Slug.sanitize(rawSlug), base: worktreeBase, root: root)

        let add = try await git.run(["worktree", "add", path, "-b", branch, baseSHA], in: root)
        if !add.ok {
            // Roll back any half-made artifacts so a failed create lands in `failed`
            // cleanly rather than leaking a worktree/branch (WORKTREE_MANAGER §3).
            _ = try? await git.run(["worktree", "remove", "--force", path], in: root)
            _ = try? await git.run(["branch", "-D", branch], in: root)
            throw GitError.commandFailed(
                command: "git worktree add \(path)", status: add.status, stderr: add.stderr)
        }
        return Worktree(sessionID: session, path: path, branch: branch, baseSHA: baseSHA, createdAt: now())
    }

    /// The commit the new worktree starts at.
    ///
    /// A pinned SHA is used as itself and never looked up through a branch name: the whole point
    /// of pinning is that the visible ref may point somewhere else — a materialized start
    /// deliberately preserves a divergent local branch rather than moving it — so resolving the
    /// name would silently base the session on unrelated work. It is still verified to be a
    /// commit that exists *here*, because a SHA that names nothing locally is not a base.
    private func resolveBase(_ base: GitRef, pinnedSHA: String?, in root: String) async throws
        -> String
    {
        if let pinnedSHA {
            let hex = CharacterSet(charactersIn: "0123456789abcdef")
            guard pinnedSHA.count == 40 || pinnedSHA.count == 64,
                CharacterSet(charactersIn: pinnedSHA).isSubset(of: hex)
            else {
                throw GitError.baseResolutionFailed(ref: pinnedSHA, stderr: "not a full object ID")
            }
            let verify = try await git.run(
                ["rev-parse", "--verify", "--quiet", "\(pinnedSHA)^{commit}"], in: root)
            let resolved = verify.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard verify.ok, resolved == pinnedSHA else {
                throw GitError.baseResolutionFailed(ref: pinnedSHA, stderr: verify.stderr)
            }
            return pinnedSHA
        }

        var baseResult = try await git.run(["rev-parse", "--verify", "\(base.value)^{commit}"], in: root)
        if !baseResult.ok, !base.value.contains("/"),
           let remoteRef = await remoteTrackingRef(for: base.value, in: root) {
            // The base exists only as a remote-tracking branch — a fresh clone (e.g. a Nucleic
            // Control repo) has just its checked-out default branch as a local ref; every other
            // branch is only `origin/<name>`. Materialize a local branch tracking the remote so
            // this worktree's base resolves AND a later merge/autoship into the same branch
            // (also a local-ref op) works. Best-effort: re-resolve regardless of the result, so
            // a concurrent create that already made the branch still proceeds.
            _ = try? await git.run(["branch", "--track", base.value, remoteRef], in: root)
            baseResult = try await git.run(["rev-parse", "--verify", "\(base.value)^{commit}"], in: root)
        }
        guard baseResult.ok else {
            throw GitError.baseResolutionFailed(ref: base.value, stderr: baseResult.stderr)
        }
        return baseResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The remote-tracking ref (e.g. `origin/dev`) for a bare branch `name`, or nil if no remote
    /// has it. Tries `origin` first (the usual case for a clone), then any other remote. Used to
    /// recover a base branch that exists only remotely in a fresh clone.
    private func remoteTrackingRef(for name: String, in root: String) async -> String? {
        var remotes = ["origin"]
        if let listed = try? await git.run(["remote"], in: root), listed.ok {
            for r in listed.stdout.split(whereSeparator: \.isNewline).map(String.init)
            where !r.isEmpty && !remotes.contains(r) {
                remotes.append(r)
            }
        }
        for remote in remotes {
            let ref = "\(remote)/\(name)"
            if (try? await git.run(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"], in: root))?.ok == true {
                return ref
            }
        }
        return nil
    }

    /// Initializes a fresh git repo at `root` on `branch` and seeds an empty commit so
    /// `worktree add` has a base to branch from. Called from `create` when the target
    /// directory isn't a git repo yet, instead of failing with `.notAGitRepo`.
    private func initializeRepo(at root: String, branch: String) async throws {
        // Same `git init -b <branch>` + seed-commit setup used eagerly when a new project is
        // created on disk; kept in one place on `ProjectCloner` so the lazy and eager paths
        // can't drift.
        try await ProjectCloner(git: git).initRepo(at: root, branch: GitRef(branch))
    }

    /// Ensures `.nucleic/` is in the repo's local exclude file when the worktree base
    /// lives inside the working tree (the default `<repoRoot>/.nucleic/worktrees`). Uses
    /// `.git/info/exclude` rather than the tracked `.gitignore` so the user's committed
    /// files are never touched. A no-op when the base is outside the repo (custom override).
    private func excludeNucleicDir(inRepoRoot root: String, worktreeBase: String) async throws {
        let nucleicDir = (root as NSString).appendingPathComponent(".nucleic")
        guard worktreeBase == nucleicDir || worktreeBase.hasPrefix(nucleicDir + "/") else { return }

        let gitDir = try await git.run(["rev-parse", "--git-common-dir"], in: root)
        guard gitDir.ok else { return }
        var common = gitDir.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !common.hasPrefix("/") {
            common = (root as NSString).appendingPathComponent(common)
        }
        let infoDir = (common as NSString).appendingPathComponent("info")
        let excludePath = (infoDir as NSString).appendingPathComponent("exclude")

        let entry = ".nucleic/"
        let existing = (try? String(contentsOfFile: excludePath, encoding: .utf8)) ?? ""
        let alreadyExcluded = existing
            .split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == entry }
        if alreadyExcluded { return }

        try FileManager.default.createDirectory(atPath: infoDir, withIntermediateDirectories: true)
        var updated = existing
        if !updated.isEmpty && !updated.hasSuffix("\n") { updated += "\n" }
        updated += entry + "\n"
        try updated.write(toFile: excludePath, atomically: true, encoding: .utf8)
    }

    /// Finds a free `(dir, branch)` pair, deduping with a numeric suffix on collision.
    /// Serialized by the actor, so there's no TOCTOU between the check and `worktree add`.
    private func allocate(slug desired: String, base: String, root: String) async throws -> (String, String) {
        var n = 1
        while n <= 1000 {
            let candidate = n == 1 ? desired : "\(desired)-\(n)"
            let branch = "nucleic/\(candidate)"
            let path = (base as NSString).appendingPathComponent(candidate)
            let branchExists = try await git.run(
                ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: root).ok
            if !branchExists && !FileManager.default.fileExists(atPath: path) {
                return (path, branch)
            }
            n += 1
        }
        throw GitError.worktreeExists(path: (base as NSString).appendingPathComponent(desired))
    }

    // MARK: status & diff

    public func status(of worktree: Worktree) async throws -> WorktreeStatus {
        let porcelain = try await git.checked(
            ["status", "--porcelain=v2", "--untracked-files=all"], in: worktree.path)
        let isDirty = porcelain.split(separator: "\n").contains { line in
            guard let first = line.first else { return false }
            return first == "1" || first == "2" || first == "u" || first == "?"
        }
        let conflicts = try await conflictedPaths(in: worktree.path)
        let stat = try await diffStat(of: worktree)
        let (behind, ahead) = try await aheadBehind(of: worktree)
        return WorktreeStatus(
            isDirty: isDirty, ahead: ahead, behind: behind, diffStat: stat, conflicts: conflicts)
    }

    public func diff(of worktree: Worktree, _ options: DiffOptions = DiffOptions()) async throws -> Diff {
        var files: [FileDiff] = []

        let numstat = try await git.checked(["diff", "--numstat", worktree.baseSHA, "--"], in: worktree.path)
        let addRem = Self.parseNumstat(numstat)
        let nameStatus = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--name-status", "--find-renames", worktree.baseSHA, "--"],
            in: worktree.path)
        var patch = try await git.checked(["diff", worktree.baseSHA, "--"], in: worktree.path)

        for entry in Self.parseNameStatus(nameStatus) {
            let ar = addRem[entry.path] ?? (0, 0)
            files.append(
                FileDiff(path: entry.path, oldPath: entry.oldPath, status: entry.status,
                         added: ar.added, removed: ar.removed))
        }

        if options.includeUntracked {
            for path in try await untrackedPaths(in: worktree.path) {
                let added = try await untrackedAddedLines(path: path, in: worktree.path)
                let r = try await git.run(["diff", "--no-index", "--", "/dev/null", path], in: worktree.path)
                patch += r.stdout
                files.append(FileDiff(path: path, oldPath: nil, status: .untracked, added: added, removed: 0))
            }
        }

        let stat = DiffStat(
            filesChanged: files.count,
            added: files.reduce(0) { $0 + $1.added },
            removed: files.reduce(0) { $0 + $1.removed })
        return Diff(stat: stat, files: files.sorted { $0.path < $1.path }, patch: patch)
    }

    /// Repo-relative files this session has changed that are **not yet present in
    /// `target`** — its lock footprint (the files it has "borrowed").
    ///
    /// The footprint intersects "what the session itself contributed, not yet in `target`"
    /// with "what still differs from `target`'s tip": a file is held only while the session
    /// has its own unmerged content for it. Once the work lands, those files drop out and
    /// the lock is released.
    ///
    /// "What the session contributed" is anchored at the *current* merge base of `target`
    /// and `HEAD` (the three-dot `target...HEAD` diff), **not** the fixed fork point
    /// `worktree.baseSHA`. This is what releases the lock after a merge: once the session's
    /// commits land in `target`, the merge base advances to the session tip and the
    /// three-dot diff empties — even if `target` later moves *past* those same files (other
    /// sessions, or the user, editing them after this session merged). A fixed-`baseSHA`
    /// anchor would keep re-locking such files forever, since they'd still differ from a
    /// since-advanced `target`. Uncommitted working-tree edits (`git diff HEAD`) and
    /// untracked files are unioned in so in-flight work still counts as held. Robust across
    /// merge/squash/rebase: the content gate (`differing`) releases squashes/rebases at the
    /// moment they land, and the moving merge base releases ancestry-preserving merges even
    /// after `target` advances.
    ///
    /// **`--no-renames` is deliberate** (LOCKING §4.4). With rename detection on, `--name-only`
    /// prints only a rename's *destination*, so a session that edited `Old.swift` and then
    /// `git mv`'d it dropped `Old.swift` from this set — and a lock held on that path was read as
    /// landed while the deletion was still unmerged, freeing it for a sibling to recreate. Without
    /// detection git reports the pair as a delete plus an add, so both paths stay accounted for.
    /// The set is only ever *larger* this way, which is the safe direction for everything built on
    /// it: locks are held rather than dropped, and the autoship footprint is a non-empty check.
    /// (`diff(of:)` keeps `--find-renames` — there a rename is a thing to *display*, not to hold.)
    public func unmergedFiles(of worktree: Worktree, into target: GitRef) async throws -> [String] {
        let sinceMergeBase = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--name-only", "--no-renames",
             "\(target.value)...HEAD", "--"], in: worktree.path)
        let uncommitted = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--name-only", "--no-renames", "HEAD", "--"],
            in: worktree.path)
        let untracked = Set(try await untrackedPaths(in: worktree.path))
        var changed = Set(sinceMergeBase.split(separator: "\n").map(String.init))
        changed.formUnion(uncommitted.split(separator: "\n").map(String.init))
        changed.formUnion(untracked)
        guard !changed.isEmpty else { return [] }

        let vsTarget = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--name-only", "--no-renames", target.value, "--"],
            in: worktree.path)
        var differing = Set(vsTarget.split(separator: "\n").map(String.init))
        differing.formUnion(untracked)  // untracked files have no counterpart in target

        return changed.intersection(differing).sorted()
    }

    public func shippableFiles(of worktree: Worktree, into target: GitRef) async throws -> [String] {
        let unmerged = try await unmergedFiles(of: worktree, into: target)
        let unshippable = await ShipExclusion.unshippable(unmerged, in: worktree.path, git: git)
        guard !unshippable.isEmpty else { return unmerged }
        // Only a file the target lacks is kept out; one it already tracks ships like any edit.
        let inTarget = try await blobSHAs(of: worktree, ref: target, paths: unshippable)
        let keptOut = Set(unshippable.filter { inTarget[$0] == nil })
        return unmerged.filter { !keptOut.contains($0) }
    }

    /// Blob shas for `paths` as they exist in `ref` — the "has the parent itself moved?" input to
    /// the landed check (LOCKING §4.4). A path absent from `ref` is simply absent from the result.
    /// One `ls-tree` per call, so a holder's whole held set normally costs a single process.
    ///
    /// "Normally": the held set is sized by the session's whole divergence from its parent
    /// (`AppStore.reconstructLocks` seeds one lock per unmerged file), so it can exceed what one
    /// argv holds — which used to abort the app outright rather than fail the call. `runSpliced`
    /// splits it; `ls-tree` is a pathspec-filtered read, so per-batch output concatenates cleanly.
    public func blobSHAs(
        of worktree: Worktree, ref: GitRef, paths: [String]
    ) async throws -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        // `-z` so paths with spaces/newlines survive intact (and no C-quoting to unescape).
        let out = try await git.checkedSpliced(
            ["-c", "core.quotePath=false", "ls-tree", "-z", ref.value, "--"], paths,
            in: worktree.path)
        var shas: [String: String] = [:]
        for entry in out.split(separator: "\0") {
            // "<mode> <type> <sha>\t<path>"
            let halves = entry.split(separator: "\t", maxSplits: 1)
            guard halves.count == 2 else { continue }
            let meta = halves[0].split(separator: " ")
            guard meta.count >= 3 else { continue }
            shas[String(halves[1])] = String(meta[2])
        }
        return shas
    }

    /// The multi-step git operation currently in progress in `worktree` (`"rebase"`, `"merge"`,
    /// `"cherry-pick"`, `"revert"`, `"bisect"`), or nil when the tree is settled.
    ///
    /// These states are transient and the working tree is *not* authoritative during them — a
    /// rebase checks the target out before replaying, so mid-flight every path the session
    /// changed transiently matches the parent. Lock release must not act on that snapshot
    /// (LOCKING §4.4).
    /// Resolved with plain file reads, deliberately **not** `git rev-parse` — this runs for every
    /// holder on every reconcile pass, and a subprocess per holder per tick is real cost on the
    /// hot path (the rest of the pass is lazy and usually spawns nothing). The resolution itself
    /// lives in `HydrangeaGitWorktreeStateProbe` so that the Hydrangea capture barrier asks
    /// exactly the same question of exactly the same per-worktree Git directory.
    public func operationInProgress(of worktree: Worktree) async throws -> String? {
        HydrangeaGitWorktreeStateProbe.operationInProgress(ofWorktree: worktree.path)?.rawValue
    }

    /// Stat-level fingerprint of everything the §4.4 landed check reads from git's on-disk state
    /// for `worktreePath` against `parentRef` — the reconcile poll's cheap "did anything move?"
    /// probe. Pure file reads (like `operationInProgress`, and for the same reason: this runs for
    /// every holder on every pass, where the checks it guards cost ~5 subprocesses each).
    ///
    /// Pins: `HEAD` (detached sha / which branch), the worktree branch's loose ref (its tip), the
    /// index file (staged state), the parent ref's tip — with `packed-refs` as the stamp for any
    /// ref not loose — and a stat of each **held path's working file**. Any commit, merge, rebase,
    /// reset, checkout, or parent advance — on either side — changes one of the git stamps; an
    /// uncommitted agent write to a held file (which touches neither HEAD, index, nor any ref, yet
    /// is exactly what *arms* the landed check's divergence memory) changes that file's own stamp.
    /// Held sets are small, so the per-file stats stay cheap.
    ///
    /// Returns nil when the path isn't a git worktree (or its metadata is unreadable), and when a
    /// held path is a DIRECTORY — an area lock, whose divergence can move with any nested write; a
    /// stat can't pin that and a recursive walk is unbounded. The caller must treat nil as "always
    /// recompute", failing open toward the expensive-but-correct path.
    public static func lockStateFingerprint(
        worktreePath: String, parentRef: String, heldPaths: [String]
    ) -> String? {
        let fm = FileManager.default
        let dotGit = (worktreePath as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit, isDirectory: &isDirectory) else { return nil }
        var gitDir = dotGit
        if !isDirectory.boolValue {
            guard let contents = try? String(contentsOfFile: dotGit, encoding: .utf8),
                let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
            else { return nil }
            let pointer = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = pointer.hasPrefix("/")
                ? pointer
                : (worktreePath as NSString).appendingPathComponent(pointer)
        }
        // Shared refs (refs/heads, packed-refs) live in the COMMON dir; a linked worktree's
        // `commondir` file points there, the main worktree's git dir is its own common dir.
        var commonDir = gitDir
        let commonPointerPath = (gitDir as NSString).appendingPathComponent("commondir")
        if let pointer = (try? String(contentsOfFile: commonPointerPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !pointer.isEmpty {
            commonDir = pointer.hasPrefix("/")
                ? pointer
                : (gitDir as NSString).appendingPathComponent(pointer)
        }

        func stamp(_ path: String) -> String {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                let mtime = attrs[.modificationDate] as? Date
            else { return "absent" }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            return "\(mtime.timeIntervalSinceReferenceDate)/\(size)"
        }
        // A loose ref's content IS its tip; a ref that's packed (or a raw sha, which no file
        // matches) falls back to the packed-refs stamp, which moves on any repack or packed update.
        func refStamp(_ ref: String) -> String {
            let candidates =
                ref.hasPrefix("refs/") ? [ref] : ["refs/heads/\(ref)", "refs/remotes/\(ref)"]
            for candidate in candidates {
                let path = (commonDir as NSString).appendingPathComponent(candidate)
                if let sha = try? String(contentsOfFile: path, encoding: .utf8) {
                    return sha.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return "packed:" + stamp((commonDir as NSString).appendingPathComponent("packed-refs"))
        }

        let headPath = (gitDir as NSString).appendingPathComponent("HEAD")
        guard let head = try? String(contentsOfFile: headPath, encoding: .utf8) else { return nil }
        let headContent = head.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = [headContent]
        if headContent.hasPrefix("ref:") {
            let ref = headContent.dropFirst("ref:".count).trimmingCharacters(in: .whitespaces)
            parts.append(refStamp(ref))
        }
        parts.append(stamp((gitDir as NSString).appendingPathComponent("index")))
        parts.append(refStamp(parentRef))
        // The held working files themselves — absent stamps to "absent", so creating a
        // previously-unwritten held file (the classic pre-write edit-gate hold) changes the print.
        for held in heldPaths.sorted() {
            let path = (worktreePath as NSString).appendingPathComponent(held)
            var heldIsDirectory: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &heldIsDirectory),
                heldIsDirectory.boolValue {
                return nil  // area lock: un-pinnable, recompute every pass
            }
            parts.append("\(held)=\(stamp(path))")
        }
        return parts.joined(separator: "|")
    }

    private func diffStat(of worktree: Worktree) async throws -> DiffStat {
        var files = Set<String>()
        var added = 0
        var removed = 0
        let numstat = try await git.checked(["diff", "--numstat", worktree.baseSHA, "--"], in: worktree.path)
        for (path, ar) in Self.parseNumstat(numstat) {
            files.insert(path)
            added += ar.added
            removed += ar.removed
        }
        for path in try await untrackedPaths(in: worktree.path) {
            files.insert(path)
            added += try await untrackedAddedLines(path: path, in: worktree.path)
        }
        return DiffStat(filesChanged: files.count, added: added, removed: removed)
    }

    private func aheadBehind(of worktree: Worktree) async throws -> (behind: Int, ahead: Int) {
        let out = try await git.checked(
            ["rev-list", "--left-right", "--count", "\(worktree.baseSHA)...HEAD"], in: worktree.path)
        let parts = out.split { $0 == "\t" || $0 == " " }.compactMap { Int($0) }
        guard parts.count == 2 else { return (0, 0) }
        return (parts[0], parts[1])
    }

    // MARK: finalize

    public func finalize(
        _ worktree: Worktree, commit: CommitOption,
        onCommit: (@Sendable () async -> Void)? = nil
    ) async throws {
        switch commit {
        case .auto(let message):
            // Everything but untracked build output the repo doesn't ignore, which would otherwise
            // live on in the chat's branch and its Hydrangea history.
            // The guard is the SDK's (shared with the snapshotter), so it takes the SDK's runner;
            // it only lists and stages, which need none of the Managed Git credentials.
            try await GeneratedOutputGuard.stageAll(
                in: worktree.path, git: HydrangeaCore.GitRunner(executable: git.executable))
            try await commitStaged(worktree, message: message, onCommit: onCommit)
        case .manual:
            let porcelain = try await git.checked(["status", "--porcelain"], in: worktree.path)
            if !porcelain.isEmpty { throw GitError.dirtyTree(path: worktree.path) }
        case .none:
            break
        }
    }

    @discardableResult
    public func finalizeForShip(
        _ worktree: Worktree, against target: GitRef, message: String,
        onCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> [String] {
        try await GeneratedOutputGuard.stageAll(
            in: worktree.path, git: HydrangeaCore.GitRunner(executable: git.executable))
        // Everything the branch would bring its target that the target never had: the index
        // against the merge base covers both what was just staged and what the agent committed
        // itself. With no merge base (an unrelated or missing target) only the new staging counts.
        let mergeBase = (try? await git.checked(["merge-base", "HEAD", target.value], in: worktree.path))
            .flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
        let added = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--cached", "--name-only", "--no-renames",
             "--diff-filter=A", mergeBase, "--"], in: worktree.path)
        let keptOut = await ShipExclusion.unshippable(
            added.split(separator: "\n").map(String.init), in: worktree.path, git: git)
        if !keptOut.isEmpty {
            // Index only: the files stay in the checkout, now untracked. One the agent committed
            // leaves the branch in the commit below, so the target never receives it.
            try await git.checkedSpliced(
                ["rm", "--cached", "-q", "--ignore-unmatch", "--"],
                keptOut.map { ":(literal)\($0)" }, in: worktree.path)
        }
        try await commitStaged(worktree, message: message, onCommit: onCommit)
        return keptOut
    }

    /// Commit whatever is staged in `worktree`, if anything.
    private func commitStaged(
        _ worktree: Worktree, message: String, onCommit: (@Sendable () async -> Void)?
    ) async throws {
        let staged = try await git.run(["diff", "--cached", "--quiet"], in: worktree.path)
        guard staged.status != 0 else { return }  // 1 ⇒ there are staged changes to commit
        // Commit as the Managed Git identity, signed with the configured Managed Git key. For
        // a Nucleic-managed key that means author = Nucleic, signed with that key; for a user
        // `.ssh` key it's the human's identity signed with their key when they opted in.
        // `commitConfig` also guarantees a managed-key project never falls through to the
        // host's ambient signing key — it signs with the managed key or leaves the commit
        // unsigned. Empty flags + env for `.none`/`.token`, so the commit runs as before.
        let (commitFlags, commitEnv, commitCleanup) = GitHubCredentialProvisioner.commitConfig()
        defer { commitCleanup() }
        try await git.checked(
            commitFlags + ["commit", "-m", message], in: worktree.path, env: commitEnv)
        await onCommit?()
    }

    // MARK: integrate

    public func integrate(
        _ worktree: Worktree, in project: Project, into target: GitRef,
        strategy: IntegrationStrategy, message: String? = nil,
        onStash: (@Sendable () async -> Void)? = nil,
        onSync: (@Sendable () async -> Void)? = nil,
        onSigned: (@Sendable (String) async -> Void)? = nil
    ) async throws -> IntegrationResult {
        let root = project.rootPath
        let commitMessage = message ?? "Merge \(worktree.branch) into \(target.value)"

        // Integration lands in the *target's checkout context* (WORKTREE_MANAGER §6.2).
        // Doing it in a real checkout (rather than via a detached worktree + ref bump)
        // keeps that checkout's HEAD, index, and working tree in sync; a ref bump on a
        // checked-out branch would desync it and make it look dirty.
        //
        // `target` is usually the main working copy's branch, but it may live in a
        // *separate* worktree — e.g. a gated dev→staging→rc→main flow where the main
        // checkout sits on `staging` while `dev` is checked out elsewhere. `git checkout
        // target` in a tree where target is already checked out by another worktree fails
        // ("'dev' is already checked out at ..."), so resolve target's actual checkout and
        // merge there; only fall back to checking out target in root when no worktree holds it.
        let listing = try await git.checked(["worktree", "list", "--porcelain"], in: root)
        let targetCheckout = Self.parseWorktreeBranches(listing)[target.value]
        let mergeDir = targetCheckout ?? root

        // Journaled (incident D8): a kill anywhere below must leave enough on disk to finish or
        // undo exactly what happened. First settle any earlier interrupted operation on this
        // repository — proven steps finish, ambiguity keeps blocking the checkouts it involves —
        // then refuse to start on a target or source that is mid-operation or unreadable.
        let journal = try await GitOperationJournal.forRepository(at: root, git: git)
        let reconciler = GitOperationReconciler(git: git)
        let targetPath = GitOperationSafety.canonicalPath(mergeDir)
        let sourcePath = GitOperationSafety.canonicalPath(worktree.path)
        var pending: [String] = []
        for settlement in await reconciler.reconcileAll(in: journal) {
            switch settlement {
            case .unreadable(let path, _):
                pending.append((path as NSString).lastPathComponent)
            case .ownedElsewhere(let record), .deferred(let record, _):
                if record.blocks(checkoutPath: targetPath) || record.blocks(checkoutPath: sourcePath) {
                    pending.append(record.operationID)
                }
            case .needsAttention(let record), .foreign(let record):
                if record.blocks(checkoutPath: targetPath) || record.blocks(checkoutPath: sourcePath) {
                    pending.append(record.operationID)
                }
            case .completed, .retained:
                break
            }
        }
        guard pending.isEmpty else {
            throw GitOperationJournalError.pendingRecovery(operationIDs: pending, checkout: mergeDir)
        }
        let targetProbe = try await GitOperationSafety.requireSettled(mergeDir, git: git)
        let sourceProbe = try await GitOperationSafety.requireSettled(worktree.path, git: git)
        guard let targetIdentity = targetProbe.identity, let sourceIdentity = sourceProbe.identity,
              targetIdentity.commonDir == journal.commonDir
        else { throw GitOperationJournalError.repositoryUnreadable(mergeDir) }
        let sourceOID = try await git.checked(
            ["rev-parse", "--verify", "\(worktree.branch)^{commit}"], in: root)
        // A target with no local branch yet is created by `checkout`'s remote DWIM below; its
        // pre-integration commit is journaled once it exists.
        let targetOID = (try? await git.checked(
            ["rev-parse", "--verify", "\(target.value)^{commit}"], in: root)) ?? ""
        let strategyName: String
        switch strategy {
        case .merge: strategyName = "merge"
        case .squash: strategyName = "squash"
        case .rebase: strategyName = "rebase"
        }
        let started = Date()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion,
            operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: started, updatedAt: started,
            owner: .current, commonDir: journal.commonDir,
            target: .init(
                checkout: targetIdentity, ref: target.value, oidBefore: targetOID,
                originalBranch: targetProbe.headBranch, originalHeadOID: targetProbe.headOID),
            source: .init(checkout: sourceIdentity, branch: worktree.branch, oid: sourceOID),
            strategy: strategyName, commitMessage: commitMessage, stash: nil, resultOID: nil,
            resync: nil, phase: .intent, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .intent, at: started)]))

        do {
            try lease.checkpoint(.intent)

            // Precondition: the merge must run on a *clean* target tree, or it could clobber
            // uncommitted work there. A dirty target checkout used to abort the integration
            // outright (`GitError.dirtyTree`) — and since the target is shared, a single stray
            // untracked file in the root `dev` checkout blocked autoship for *every* session at
            // once. Instead of failing, set the dirt aside in a stash, merge on the now-clean
            // tree, then restore it by its exact OID. The stash is journaled and pinned, so
            // nothing the user had is ever lost, even to a kill (WORKTREE_MANAGER §6.2).
            if try await stashDirt(in: mergeDir, label: target.value, lease: lease) != nil {
                await onStash?()
            }

            // Commit the integration as the Managed Git identity, signed with the configured Managed
            // Git key: for a Nucleic-managed key the merge/squash/rebase commit is authored as Nucleic
            // and signed with that key; for a user `.ssh` key it's the human's identity, signed with
            // their key when they opted in. `commitConfig` guarantees a managed-key project never
            // falls through to the host's ambient signing key (it signs with the managed key or leaves
            // the commit unsigned), and returns empty flags + env for `.none`/`.token` so the commands
            // run exactly as before. (`provisionHost`, used for the push below, pins only transport.)
            let (commitFlags, commitEnv, commitCleanup) = GitHubCredentialProvisioner.commitConfig()
            defer { commitCleanup() }

            // When a worktree already holds `target`, mergeDir is on target by construction;
            // only when falling back to root do we need to switch it onto target (safe — clean).
            if targetCheckout == nil {
                let currentBranch = try await git.run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: mergeDir)
                let onTarget = currentBranch.ok
                    && currentBranch.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == target.value
                if !onTarget {
                    try lease.advance(to: .checkoutIntent)
                    try await git.checked(["checkout", target.value], in: mergeDir)
                    try lease.advance(to: .checkedOut)
                    try lease.checkpoint(.checkedOut)
                }
            }
            // The commit the integration starts from, as the checkout now has it: what recovery
            // compares against to tell "nothing landed" from "landed" from "someone else moved it".
            let base = try await git.checked(["rev-parse", "--verify", "HEAD^{commit}"], in: mergeDir)
            try lease.update {
                $0.target.oidBefore = base
                $0.phase = .integrating
            }

            // Undo the stopped integration, then let the reconciler prove the rollback and
            // restore the stash — the same code that finishes it after a kill.
            func conflicted(in cwd: String, abort: [String]) async throws -> IntegrationResult {
                let conflicts = try await conflictedPaths(in: cwd)
                try lease.update {
                    $0.phase = .rollingBack
                    $0.outcome = .conflicted
                }
                _ = try? await git.run(abort, in: cwd)
                if strategy == .squash { removeSquashMessage(in: targetIdentity.gitDir) }
                _ = try await reconciler.settle(lease)
                return .conflicted(conflicts.map(ConflictedPath.init))
            }

            switch strategy {
            case .merge:
                let merge = try await git.run(
                    commitFlags + ["merge", "--no-ff", "-m", commitMessage, worktree.branch],
                    in: mergeDir, env: commitEnv)
                try lease.checkpoint(.integrationApplied)
                if !merge.ok { return try await conflicted(in: mergeDir, abort: ["merge", "--abort"]) }

            case .squash:
                let merge = try await git.run(["merge", "--squash", worktree.branch], in: mergeDir)
                try lease.checkpoint(.squashStaged)
                // `--squash` sets no MERGE_HEAD, so `git merge --abort` can't undo a conflicted
                // squash. `reset --merge` is its inverse here (it is what `merge --abort` runs):
                // the tree was clean before the squash, so it undoes exactly what the squash
                // staged — and refuses, rather than discarding, anything it can't account for.
                if !merge.ok { return try await conflicted(in: mergeDir, abort: ["reset", "--merge", "HEAD"]) }
                // --squash stages without committing; commit unless the branch was a no-op.
                let staged = try await git.run(["diff", "--cached", "--quiet"], in: mergeDir)
                if staged.status != 0 {
                    try await git.checked(
                        commitFlags + ["commit", "-m", commitMessage], in: mergeDir, env: commitEnv)
                } else {
                    // A no-op squash may still leave SQUASH_MSG, which reads as a pending squash.
                    removeSquashMessage(in: targetIdentity.gitDir)
                }
                try lease.checkpoint(.integrationApplied)

            case .rebase:
                // Replay the session branch onto target (linear history), then
                // fast-forward the (clean, checked-out) target to it. The replayed commits are
                // re-created here, so the commit config makes them carry the Managed Git signature
                // (and, for a managed key, its committer identity — git's default merge-backend
                // rebase honors both commit.gpgsign and the `-c user.*` overrides).
                let rebase = try await git.run(
                    commitFlags + ["rebase", target.value], in: worktree.path, env: commitEnv)
                if !rebase.ok { return try await conflicted(in: worktree.path, abort: ["rebase", "--abort"]) }
                let ff = try await git.run(["merge", "--ff-only", worktree.branch], in: mergeDir)
                guard ff.ok else {
                    throw GitError.commandFailed(
                        command: "git merge --ff-only \(worktree.branch)", status: ff.status, stderr: ff.stderr)
                }
                try lease.checkpoint(.integrationApplied)
            }

            let head = try await git.checked(["rev-parse", "HEAD"], in: mergeDir)
            try lease.update {
                $0.resultOID = head
                $0.phase = .integrated
                $0.outcome = .clean
            }
            try lease.checkpoint(.resultReceipt)
            // Surface commit signing as a transcript note: when the host has signing configured
            // (`commit.gpgsign` + a usable GPG/SSH key) git records a signature on the commit this
            // integration just created, so callers can report that the shipped commit was signed.
            if let onSigned, await commitIsSigned(head, in: mergeDir) { await onSigned(head) }
            // The session's work now lives in `target`, but the session's own branch still
            // forks from the pre-merge base — so its next turn would start out of date with
            // (and behind) what it just shipped. Pull the freshly-updated target back into the
            // session branch in its own worktree so it stays in sync for future edits. Before the
            // restoration: it touches only the session worktree, and leaves the restoration as
            // the operation's last step.
            await resyncBranch(worktree, with: target, onSync: onSync, lease: lease)
            // Restore the set-aside dirt by exact OID — or, when it would collide with what was
            // merged, keep it (stash entry and recovery ref) and say so in the journal. The
            // integration itself has landed either way.
            _ = try await reconciler.settle(lease)
            return .clean(mergedInto: target, commit: head)
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            // Undo what is provably this operation's partial integration and restore the stash;
            // anything unproven stays journaled for recovery.
            if lease.isHeld { _ = try await reconciler.settle(lease) }
            throw error
        }
    }

    private func removeSquashMessage(in gitDir: String) {
        try? FileManager.default.removeItem(
            atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))
    }

    /// Whether the commit at `ref` carries a recorded signature — detected from the presence of a
    /// `gpgsig` header on the raw commit object (`git cat-file commit`). This is deliberately *not*
    /// git's `%G?`/`%GG` verification placeholders: those report the *verification* result, which
    /// for an SSH signature collapses to "no signature" (`%G?` → "N", `%GG` → empty) whenever no
    /// `gpg.ssh.allowedSignersFile` is configured — the common case on a dev host — so a genuinely
    /// signed commit gets misreported as unsigned. Reading the stored signature header instead
    /// depends on no verifier the host may not have set up. Best-effort — a failed query reports
    /// "unsigned" rather than throwing, so a missing signing note can't fail a good integration.
    private func commitIsSigned(_ ref: String, in cwd: String) async -> Bool {
        guard let result = try? await git.run(["cat-file", "commit", ref], in: cwd),
              result.ok else { return false }
        // The commit object's headers precede the first blank line; a signed commit carries a
        // `gpgsig` header there (an SSH signature is stored under `gpgsig`, just like GPG).
        for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { break }  // end of headers, start of the message
            if line.hasPrefix("gpgsig ") { return true }
        }
        return false
    }

    /// Sets aside any uncommitted changes (tracked edits *and* untracked files) in `cwd`
    /// so an integration can run on a clean tree, returning the exact stash OID (nil when the
    /// tree was already clean). The stash carries a descriptive label naming the operation, so
    /// a retained stash is easy to find with `git stash list` and recovery can find its own.
    ///
    /// The intent (label + base commit) is journaled before `stash push`; the receipt is the
    /// stash found by that unique label — never `stash@{0}`, which a concurrent push from any
    /// other checkout of the repository may own — proven ours by its first parent, then pinned
    /// under `refs/nucleic-recovery/<op>/stash` and journaled.
    private func stashDirt(
        in cwd: String, label: String, lease: GitOperationLease
    ) async throws -> String? {
        let status = try await git.checked(["status", "--porcelain"], in: cwd)
        guard !status.isEmpty else { return nil }
        let base = try await git.checked(["rev-parse", "--verify", "HEAD^{commit}"], in: cwd)
        let operationID = lease.record.operationID
        let message = "nucleic-autoship \(operationID): set aside \(label) changes before merge"
        try lease.update {
            $0.stash = .init(label: message, baseOID: base)
            $0.phase = .stashIntent
        }
        let push = try await git.run(
            ["stash", "push", "--include-untracked", "-m", message], in: cwd)
        try lease.checkpoint(.stashCreated)

        let ledger = GitStashLedger(git: git)
        let labelled = try await ledger.entries(labelled: message, in: cwd)
        guard labelled.count == 1, let oid = labelled.first?.oid else {
            throw GitError.commandFailed(
                command: "git stash push", status: push.status,
                stderr: labelled.isEmpty ? push.stderr : "\(labelled.count) stashes carry \(operationID)")
        }
        let parent = try await git.checked(["rev-parse", "--verify", "\(oid)^1"], in: cwd)
        guard parent == base else {
            throw GitError.commandFailed(
                command: "git stash push", status: 1,
                stderr: "stash \(oid) does not descend from \(base)")
        }
        let ref = GitOperationJournal.recoveryRef(operationID)
        try await ledger.pin(oid, as: ref, in: cwd)
        try lease.update {
            $0.stash?.oid = oid
            $0.stash?.recoveryRef = ref
            $0.phase = .stashed
        }
        try lease.checkpoint(.stashReceipt)
        // A push that stored the stash but could not clean the tree (a dirty submodule, a
        // failed reset) leaves changes the merge would run over.
        guard push.ok, try await git.checked(["status", "--porcelain"], in: cwd).isEmpty else {
            throw GitError.dirtyTree(path: cwd)
        }
        return oid
    }

    /// After a clean integration, merge the freshly-updated `target` back into the session's
    /// own branch *in its worktree* so the session stays current for future edits — otherwise
    /// its branch keeps forking from the old base and immediately reads as behind what it just
    /// shipped (and any sibling work that landed in target meanwhile).
    ///
    /// Best-effort: the ship has already succeeded, so this must never fail it. If the resync
    /// conflicts (a sibling session landed overlapping work in target between this session's
    /// fork point and now), abort it and leave the branch exactly as it was for the user to
    /// reconcile on the next turn. `onSync` fires only when the resync actually advanced the
    /// branch, so a no-op (already up to date — e.g. after a `.rebase`/`.merge` integration)
    /// emits no note. The worktree is normally clean here: `finalize` committed its work and the
    /// squash merge ran in the target's checkout, not this one (files autoship kept out of the
    /// commit stay untracked, and `merge` itself refuses to overwrite local changes). One that is
    /// mid-operation or unreadable is left alone rather than merged over.
    ///
    /// Journaled like the rest of the integration: the session HEAD and the commit being merged
    /// are recorded first, so a kill mid-merge is aborted by recovery only when the stopped
    /// merge is provably this one. A journal write that fails skips the resync.
    private func resyncBranch(
        _ worktree: Worktree, with target: GitRef,
        onSync: (@Sendable () async -> Void)?, lease: GitOperationLease
    ) async {
        let probe = await GitOperationSafety.probe(worktree.path, git: git)
        guard probe.isSettled, let before = probe.headOID,
              let merged = try? await git.checked(
                ["rev-parse", "--verify", "\(target.value)^{commit}"], in: worktree.path),
              (try? lease.update({
                  $0.resync = .init(headBefore: before, mergedOID: merged)
                  $0.phase = .resyncing
              })) != nil
        else {
            try? lease.advance(to: .resynced)
            return
        }
        defer { try? lease.advance(to: .resynced) }
        let merge = try? await git.run(["merge", "--no-edit", target.value], in: worktree.path)
        guard merge?.ok == true else {
            _ = try? await git.run(["merge", "--abort"], in: worktree.path)
            return
        }
        let after = try? await git.run(["rev-parse", "HEAD"], in: worktree.path)
        if let after, after.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != before {
            await onSync?()
        }
    }

    // MARK: PR

    /// Pushes `worktree.branch` and opens a pull request for it. Structured (GitHub API) when a
    /// Managed Git token is configured — idempotent, returns `number`/`apiModel` from the response
    /// — else falls back to `gh pr create` (URL only; `number` best-effort parsed from it).
    ///
    /// `githubClient` lets tests inject a fake transport; production callers pass `nil` to get a
    /// live `GitHubAPIClient()`.
    public func openPullRequest(
        _ worktree: Worktree, draft: PullRequestDraft, githubClient: GitHubAPIClient? = nil
    ) async throws -> OpenedPullRequest {
        // Pin the push to the app's configured Managed Git credential (e.g. the Nucleic-managed key)
        // so the host's ssh uses it instead of falling back to — or prompting the keychain for — the
        // user's personal ~/.ssh keys. Applied to **every** origin, not just github.com: Managed Git
        // is the one git identity. A no-op when no Managed Git credential is configured.
        let (pushEnv, cleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { cleanup() }
        let remoteURL = (try? await git.checked(["remote", "get-url", "origin"], in: worktree.path, env: pushEnv))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let repoID = GitHubRepoID.from(remoteURL: remoteURL),
              repoID.kind.supportsGitHubAPI
        else {
            // Neither the structured API (needs an owner/name) nor `gh pr create` (GitHub-only) can
            // do anything useful with an unsupported or unresolvable remote — fail fast and typed
            // rather than letting `gh` produce an opaque shell error. Checked *before* the push so a
            // non-GitHub remote is never pushed to by a flow that cannot finish.
            throw GitHubAPIError.invalidRepoRemote(remoteURL)
        }
        // Network push: allow honest slowness (large pack, slow link) beyond the local-op bound.
        try await git.checked(
            ["push", "-u", "origin", worktree.branch], in: worktree.path, env: pushEnv, timeout: 600)

        if GitHubCredentialStore.loadToken() != nil {
            let client = githubClient ?? GitHubAPIClient()
            let pr = try await client.createPullRequest(
                repoID, head: worktree.branch, base: draft.base.value,
                title: draft.title, body: draft.body, draft: draft.draft)
            guard let url = pr.htmlURL.flatMap(URL.init(string:)) ?? repoID.htmlURL?.appendingPathComponent("pull/\(pr.number)") else {
                throw GitHubAPIError.decoding("pull request \(pr.number) has no usable URL")
            }
            return OpenedPullRequest(url: url, number: pr.number, apiModel: pr)
        }

        // `gh pr create` runs its own git/SSH against the remote (it can re-push the head, and queries
        // the remote), so it must inherit the same managed-credential env as the push above. Without
        // it, gh falls back to the host's ssh — the user's ssh-agent / personal `~/.ssh` keys — which
        // prompts (e.g. 1Password) and authenticates as the user's own key, NOT the Managed Git key:
        // the key ends up used only for signing, never transport. `GIT_SSH_COMMAND` pins the transport
        // here too. Drop only `GH_CONFIG_DIR`: that dir carries `git_protocol: ssh` but no gh auth, and
        // forcing it would break gh's *API* auth when no token is configured (gh resolves auth from
        // `GH_TOKEN` or the host gh login instead) — the remote is already SSH, so pr-create needs
        // nothing from it. `pushEnv` is empty when no Managed Git credential is set, so this no-ops then.
        let gh = GitRunner(executable: "gh")
        var ghEnv = pushEnv
        ghEnv.removeValue(forKey: "GH_CONFIG_DIR")
        var args = ["pr", "create", "--base", draft.base.value, "--head", worktree.branch,
                    "--title", draft.title, "--body", draft.body]
        if draft.draft { args.append("--draft") }
        let out = try await gh.checked(args, in: worktree.path, env: ghEnv)
        guard let url = out.split(separator: "\n").compactMap({ URL(string: String($0)) }).last else {
            throw GitError.commandFailed(command: "gh pr create", status: 0, stderr: "no URL in gh output: \(out)")
        }
        return OpenedPullRequest(url: url, number: Int(url.lastPathComponent), apiModel: nil)
    }

    // MARK: push

    /// Publish the session's own branch — the `.push` ship destination. Nothing is merged: this is
    /// for teams that review through the remote (PR/CI) rather than by landing work in someone's
    /// local checkout.
    ///
    /// Pushes to the branch's configured upstream when it has one, else sets one up
    /// (`push -u origin <branch>`), so the first ship establishes tracking and later ships follow
    /// wherever the user pointed the branch. Uses the same Managed Git transport env as
    /// `openPullRequest`, and the same generous network timeout — the local-op bound is far too
    /// tight for an honest first push of a large pack.
    ///
    /// A rejected push is returned, never worked around: a non-fast-forward means the remote branch
    /// moved (another machine, a rewritten history), and force-pushing that away is not a decision
    /// autoship gets to make silently.
    public func push(_ worktree: Worktree) async throws -> PushOutcome {
        let (pushEnv, cleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { cleanup() }

        let head = try await git.checked(["rev-parse", "HEAD"], in: worktree.path)
        let upstream = try await configuredUpstream(of: worktree, env: pushEnv)
        let remote = upstream?.remote ?? "origin"
        let remoteBranch = upstream?.branch ?? worktree.branch

        // A remote must exist before we can talk about "the branch's upstream" at all. Checked up
        // front so a project with no remote fails typed rather than as an opaque push error.
        let remotes = try await git.checked(["remote"], in: worktree.path, env: pushEnv)
            .split(separator: "\n").map(String.init)
        guard remotes.contains(remote) else {
            throw GitError.commandFailed(
                command: "git push \(remote) \(worktree.branch)", status: 128,
                stderr: "no remote named '\(remote)' in \(worktree.path)")
        }

        // Already published at this exact tip (a completed turn that changed nothing, or a re-ship
        // after a manual push) — skip the network write and report it.
        if let remoteSHA = try await remoteSHA(
            of: remoteBranch, remote: remote, in: worktree, env: pushEnv), remoteSHA == head {
            return .upToDate(remote: remote, branch: remoteBranch, commit: head)
        }

        var args = ["push"]
        if upstream == nil { args.append("-u") }
        args += [remote, "HEAD:refs/heads/\(remoteBranch)"]
        let result = try await git.run(args, in: worktree.path, env: pushEnv, timeout: 600)
        guard result.ok else {
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let combined = stderr.isEmpty
                ? result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : stderr
            // "rejected"/"non-fast-forward" is the remote declining our update — a normal,
            // reportable outcome. Anything else (auth, network, a hook) is a real failure.
            let lowered = combined.lowercased()
            if lowered.contains("rejected") || lowered.contains("non-fast-forward") {
                return .rejected(combined)
            }
            throw GitError.commandFailed(
                command: "git push \(remote) \(worktree.branch)", status: result.status,
                stderr: combined)
        }
        return .pushed(remote: remote, branch: remoteBranch, commit: head)
    }

    /// Whether the session has anything the remote doesn't already have: uncommitted work
    /// (which ship would commit), or committed work not yet on the upstream.
    ///
    /// The comparison is against the *remote-tracking* ref when the branch has an upstream, and
    /// against `baseSHA` when it doesn't (an unpublished branch with commits on it has unpushed
    /// work by definition). Deliberately cheap and local — no fetch — matching `unmergedFiles`,
    /// which this stands in for on the push path.
    public func hasUnpushedWork(_ worktree: Worktree) async throws -> Bool {
        let tracked = try await git.checked(
            ["status", "--porcelain", "--untracked-files=no"], in: worktree.path)
        if !tracked.isEmpty { return true }
        // An untracked file autoship would keep out (`ShipExclusion`) is not work to push.
        let untracked = try await untrackedPaths(in: worktree.path)
        if !untracked.isEmpty {
            let keptOut = await ShipExclusion.unshippable(untracked, in: worktree.path, git: git)
            if keptOut.count < untracked.count { return true }
        }

        let head = try await git.checked(["rev-parse", "HEAD"], in: worktree.path)
        if let upstream = try await configuredUpstream(of: worktree, env: [:]) {
            guard let remoteSHA = try await remoteSHA(
                of: upstream.branch, remote: upstream.remote, in: worktree, env: [:])
            else { return true }  // upstream configured but not fetched/present ⇒ assume unpushed
            return remoteSHA != head
        }
        return head != worktree.baseSHA
    }

    /// The branch's configured upstream, split into remote and remote branch name — `nil` when the
    /// branch has never been pushed (or tracks a non-remote ref, which `push -u` will re-point).
    private func configuredUpstream(
        of worktree: Worktree, env: [String: String]
    ) async throws -> (remote: String, branch: String)? {
        let remote = (try? await git.checked(
            ["config", "--get", "branch.\(worktree.branch).remote"], in: worktree.path, env: env)) ?? ""
        let merge = (try? await git.checked(
            ["config", "--get", "branch.\(worktree.branch).merge"], in: worktree.path, env: env)) ?? ""
        guard !remote.isEmpty, merge.hasPrefix("refs/heads/") else { return nil }
        return (remote, String(merge.dropFirst("refs/heads/".count)))
    }

    /// The remote's current tip for `branch`, read straight from the remote (`ls-remote`) so the
    /// answer doesn't depend on how stale our remote-tracking refs are. `nil` when the remote has
    /// no such branch, or when it can't be reached — both mean "don't claim it's up to date".
    private func remoteSHA(
        of branch: String, remote: String, in worktree: Worktree, env: [String: String]
    ) async throws -> String? {
        let result = try await git.run(
            ["ls-remote", "--heads", remote, "refs/heads/\(branch)"],
            in: worktree.path, env: env, timeout: 600)
        guard result.ok else { return nil }
        guard let line = result.stdout.split(separator: "\n").first else { return nil }
        let sha = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init)
        return sha?.isEmpty == false ? sha : nil
    }

    /// Cap a re-ground diff: skip the inline patch above this many files…
    private static let maxRegroundDiffFiles = 5
    /// …or this many bytes. Over either, the caller lists the changed paths and asks for a re-read.
    private static let maxRegroundDiffBytes = 8 * 1024

    /// Update-on-grant (LOCKING §4.5): bring a just-granted session's worktree up to `parentRef` and
    /// report which of the files it is about to edit (`requestedFiles`) the parent moved underneath
    /// it, so the agent can re-ground before editing (it `Read` them before the lock).
    ///
    /// Detection is **decoupled from the merge**: the agent's edits are uncommitted mid-turn (commits
    /// are deferred to ship time), so a working-tree `git merge` frequently refuses on a dirty tree —
    /// precisely when divergence is highest. So "did a requested file move?" is a commit-to-commit
    /// diff (`preHEAD..parentRef`), immune to the dirty tree, and the actual merge is best-effort:
    /// - **Up to date** (`parentRef` already an ancestor of `HEAD`) → `.clean`, no merge.
    /// - **Clean merge** → worktree refreshed on disk.
    /// - **Real conflict** → abort, return `conflicts` (lock kept, session paused).
    /// - **Non-conflict refusal** (dirty tree) → leave the worktree; the session proceeds on its
    ///   current base, still re-grounded by `changedFiles`/`diff` from the detection step.
    ///
    /// **Local-only by invariant — no `git fetch`.** `parentRef` is always a *local* branch (a fork
    /// base / cascade parent / ship target — all of which Nucleic checks out and merges into locally,
    /// never an `origin/*` remote-tracking ref), so this reads the freshest committed state without a
    /// network round-trip. update-on-grant runs on the lock-grant hot path, so a fetch here would add
    /// latency and a hang risk to every edit, and it would be redundant: sibling coordination is
    /// entirely local (all Nucleic sessions share this repo and land work in local branches via
    /// `integrate`). Reconciling a remote that advanced out-of-band (`origin/<name>` moved) is the
    /// explicit sync path's job, not update-on-grant's.
    public func updateFromParent(
        _ worktree: Worktree, parentRef: GitRef, requestedFiles: [String]
    ) async throws -> ParentUpdate {
        // Efficiency guard: exit 0 ⇒ parent already contained in HEAD ⇒ nothing to pull. Exit 1 ⇒
        // parent advanced ⇒ proceed. Exit ≥2 (bad/missing ref, e.g. an orphaned cascade child) ⇒
        // fail open: skip rather than attempt a doomed merge.
        let ancestor = try await git.run(
            ["merge-base", "--is-ancestor", parentRef.value, "HEAD"], in: worktree.path)
        guard ancestor.status == 1 else { return .clean }

        let preHEAD = (try await git.run(["rev-parse", "HEAD"], in: worktree.path))
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // Detection (commit-to-commit, dirty-tree-immune): which requested files did the parent move
        // relative to our pre-merge HEAD? Scoped to the requested set via a pathspec.
        let requested = Self.normalizedSet(requestedFiles)
        var changedFiles: [String] = []
        if !preHEAD.isEmpty, !requested.isEmpty {
            // Spliced: `requested` is the caller's edit set, which an Orchestra fan-out or a
            // codemod can push past what one argv holds (``GitRunner/maxArguments``).
            let names = try await git.runSpliced(
                ["-c", "core.quotePath=false", "diff", "--name-only", preHEAD, parentRef.value, "--"],
                requested.sorted(), in: worktree.path)
            if names.ok {
                changedFiles = names.stdout.split(separator: "\n")
                    .map { ConflictDetector.normalize(String($0)) }
                    .filter { requested.contains($0) }
                    .sorted()
            }
        }

        // Best-effort worktree refresh.
        let merge = try await git.run(["merge", "--no-edit", parentRef.value], in: worktree.path)
        if !merge.ok {
            let conflicts = try await conflictedPaths(in: worktree.path)
            if !conflicts.isEmpty {
                _ = try? await git.run(["merge", "--abort"], in: worktree.path)
                return ParentUpdate(
                    conflicts: conflicts.map(ConflictedPath.init), changedFiles: [], diff: "")
            }
            // Non-conflict refusal (dirty tree): fall through with the detection results.
        }

        guard !changedFiles.isEmpty else { return .clean }
        var diff = ""
        if changedFiles.count <= Self.maxRegroundDiffFiles {
            let patch = try await git.run(
                ["-c", "core.quotePath=false", "diff", preHEAD, parentRef.value, "--"] + changedFiles,
                in: worktree.path)
            if patch.ok, patch.stdout.utf8.count <= Self.maxRegroundDiffBytes { diff = patch.stdout }
        }
        // Identify *what content* moved, not just that it moved: the caller's re-ground memory
        // (SessionController) keys on these shas so a re-issued edit against already-seen parent
        // content isn't re-grounded again after a lock release/re-acquire.
        var changedBlobs: [String: String] = [:]
        for f in changedFiles {
            let blob = try? await git.run(
                ["rev-parse", "--verify", "--quiet", "\(parentRef.value):\(f)"], in: worktree.path)
            changedBlobs[f] = (blob?.ok == true)
                ? blob!.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
        return ParentUpdate(
            conflicts: [], changedFiles: changedFiles, diff: diff, changedBlobs: changedBlobs)
    }

    private static func normalizedSet(_ files: [String]) -> Set<String> {
        Set(files.map(ConflictDetector.normalize).filter { !$0.isEmpty })
    }

    // MARK: discard

    /// Remove the worktree and its branch. The caller asked for the work to go, so nothing is
    /// kept afterwards — but it runs through the same journaled path as `reclaim` (incident D12):
    /// the branch tip is pinned before the removal and the branch delete, so a kill in between
    /// leaves the commits recoverable, and a pending recovery on this checkout is respected.
    public func discard(_ worktree: Worktree, in project: Project, force: Bool) async throws {
        try await removeWorktree(
            worktree, in: project, flavor: .discard, deletingBranch: true, force: force)
    }

    // MARK: session transfer (mesh P5)

    public func createTransferBundle(
        _ worktree: Worktree, in project: Project, haveSHAs: [String], to url: URL
    ) async throws {
        let root = project.rootPath
        try? FileManager.default.removeItem(at: url)
        // The bundle carries the branch's tip; `^have` prerequisites keep it small when the
        // destination already shares history. Only pass SHAs the source actually has as objects
        // (a bad prereq fails the whole bundle), and only those the destination confirmed.
        var args = ["bundle", "create", url.path, worktree.branch]
        let usablePrereqs = try await presentSHAs(haveSHAs, in: root)
        for sha in usablePrereqs { args.append("^\(sha)") }
        let result = try await git.run(args, in: root)
        if !result.ok {
            // A rejected prerequisite (e.g. the destination's have isn't an ancestor of the
            // branch) → fall back to a prerequisite-free full-history bundle.
            let full = try await git.run(["bundle", "create", url.path, worktree.branch], in: root)
            guard full.ok else {
                throw GitError.commandFailed(
                    command: "git bundle create \(worktree.branch)", status: full.status, stderr: full.stderr)
            }
        }
    }

    public func createFromTransfer(
        bundle: URL, branch: String, baseSHA: String, destPath: String, in project: Project
    ) async throws -> Worktree {
        let root = project.rootPath
        // 1. Verify the bundle is well-formed and its prerequisites are present locally.
        let verify = try await git.run(["bundle", "verify", bundle.path], in: root)
        guard verify.ok else {
            throw GitError.commandFailed(
                command: "git bundle verify", status: verify.status, stderr: verify.stderr)
        }
        // 2. Fetch the branch head from the bundle into a fresh local ref. (Fetch — not
        //    worktree-add-from-bundle — because a bundle is a fetch source, not a worktree.)
        let fetch = try await git.run(
            ["fetch", bundle.path, "refs/heads/\(branch):refs/heads/\(branch)"], in: root)
        guard fetch.ok else {
            throw GitError.commandFailed(
                command: "git fetch <bundle>", status: fetch.status, stderr: fetch.stderr)
        }
        // 3. Check the branch out into the destination worktree.
        try FileManager.default.createDirectory(
            atPath: (destPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let add = try await git.run(["worktree", "add", destPath, branch], in: root)
        guard add.ok else {
            _ = try? await git.run(["branch", "-D", branch], in: root)
            throw GitError.commandFailed(
                command: "git worktree add \(destPath)", status: add.status, stderr: add.stderr)
        }
        // The base SHA travels from the source as the diff anchor; keep it even though the branch
        // now lives here, so status/diff match what the source showed.
        return Worktree(sessionID: SessionID(rawValue: ""), path: destPath, branch: branch,
                        baseSHA: baseSHA, createdAt: now())
    }

    public func discardAfterTransfer(_ worktree: Worktree, in project: Project) async throws {
        // Force: the branch's work now lives on the destination, so unmerged commits here are
        // expected and must not block cleanup.
        try await discard(worktree, in: project, force: true)
    }

    public func presentSHAs(_ shas: [String], in project: Project) async throws -> [String] {
        try await presentSHAs(shas, in: project.rootPath)
    }

    private func presentSHAs(_ shas: [String], in root: String) async throws -> [String] {
        var present: [String] = []
        for sha in shas where !sha.isEmpty {
            let check = try await git.run(["cat-file", "-e", "\(sha)^{commit}"], in: root)
            if check.ok { present.append(sha) }
        }
        return present
    }

    public func branchExists(_ name: String, in project: Project) async throws -> Bool {
        let result = try await git.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], in: project.rootPath)
        return result.ok
    }

    // MARK: inactive cleanup / reclaim / restore

    /// Directory names that are conventionally generated by build systems or dependency
    /// managers. `git clean -X` below is the second, essential half of the safety boundary: a
    /// matching directory is removed only when the repository itself ignores it. Thus a tracked
    /// `build/` script directory is never touched, nor is an ordinary untracked source file.
    private static let buildArtifactDirectoryNames = [
        ".build", "build", "Build", "DerivedData", ".derivedData",
        "node_modules", "target", "dist", "out", "bin", "obj",
        ".next", ".nuxt", ".svelte-kit", ".vite", ".turbo", ".parcel-cache",
        ".gradle", ".pytest_cache", ".mypy_cache", ".ruff_cache", "__pycache__",
        "coverage",
    ]

    /// Remove common build artifacts from a linked worktree without applying the dangerously
    /// broad `git clean -X` to every ignored path. Repositories routinely ignore credentials
    /// (`.env`), local fixtures, and editor state alongside generated output; limiting the clean
    /// to well-known artifact pathspecs keeps those intact. Both root and recursive pathspecs are
    /// supplied so monorepo package outputs are reclaimed too.
    public func cleanBuildArtifacts(in worktree: Worktree) async throws {
        guard FileManager.default.fileExists(atPath: worktree.path) else { return }
        let pathspecs = Self.buildArtifactDirectoryNames.flatMap { name in
            [name, ":(glob)**/\(name)"]
        } + [
            ".coverage", ":(glob)**/.coverage",
            ":(glob)**/*.dSYM", ":(glob)**/*.o", ":(glob)**/*.obj",
            ":(glob)**/*.class", ":(glob)**/*.pyc", ":(glob)**/*.pyo",
            ":(glob)**/*.profraw", ":(glob)**/*.profdata",
            ":(glob)**/*.gcda", ":(glob)**/*.gcno",
        ]
        // -X: ignored paths only; -d: directories; -ff: permit generated directories that
        // contain a nested repository (some dependency managers leave those behind).
        try await git.checked(["clean", "-ffdX", "--"] + pathspecs, in: worktree.path)
    }

    /// Reclaim the disk a worktree occupies, so an archived session that's been idle past the
    /// cleanup interval stops holding a full checkout (see `AppStore.sweepArchivedWorktrees`).
    ///
    /// Either way this starts non-destructively: any uncommitted/untracked work is committed to
    /// the branch as a WIP commit first — so removing the checkout can't lose it — then
    /// `git worktree remove` deletes only the working-tree directory.
    ///
    /// `deletingBranch` decides what happens to the branch itself:
    /// - `false` (the default) preserves it. Together with the WIP commit that makes the whole
    ///   operation reversible: `restore` re-checks the branch out at the same path with the
    ///   identical tree.
    /// - `true` follows the removal with `git branch -D`, the opt-in
    ///   `AppStore.archivedWorktreeCleanupDeletesBranch` policy. Unmerged commits are deleted
    ///   with it — this is as irreversible as `discard`, and `restore` can then only put back a
    ///   fresh checkout at `baseSHA`. The WIP commit is still made first, so the work survives
    ///   in the object store until git next prunes it (`git fsck --lost-found`).
    ///
    /// Passing `deletingBranch: true` for a checkout that's already gone is meaningful and
    /// supported: it's how the sweep finishes a branch delete that failed on an earlier pass,
    /// and how it catches up chats that were reclaimed before the policy was turned on.
    ///
    /// Incident D12: this is journaled and guarded. It refuses a checkout that is mid-rebase/
    /// merge/cherry-pick, has unmerged entries or an unreadable Git state (a WIP commit there
    /// would commit a half-applied tree), and any checkout with an unresolved recovery record.
    /// It pins the branch tip (and the worktree head after the WIP commit) under
    /// `refs/nucleic-recovery/<op>/` before it removes anything, rechecks before the removal and
    /// before the branch delete, and keeps those pins after a branch-deleting reclaim until the
    /// commits are reachable from another branch or the user acknowledges the recovery item.
    public func reclaim(
        _ worktree: Worktree, in project: Project, deletingBranch: Bool = false
    ) async throws {
        try await removeWorktree(
            worktree, in: project, flavor: .reclaim, deletingBranch: deletingBranch, force: false)
    }

    /// The journaled core of `reclaim` and `discard` (incident D12).
    ///
    /// Order, each step journaled before it is taken: intent (branch tip and head recorded, pin
    /// names reserved) → pin → WIP commit (reclaim, directory present) → recheck → removal →
    /// recheck the branch tip → `branch -D` → conclude. `conclude` — shared with launch recovery —
    /// releases the pins only when the branch still holds the pinned commits or another ref does,
    /// and otherwise keeps them under a `retained` record. A missing directory never authorizes
    /// discarding journal state or recovery refs: only Git's own stale registration is pruned,
    /// and only when it carries no in-progress operation.
    private func removeWorktree(
        _ worktree: Worktree, in project: Project,
        flavor: GitOperationRecord.ReclaimState.Flavor, deletingBranch: Bool, force: Bool
    ) async throws {
        let root = project.rootPath
        let isReclaim = flavor == .reclaim
        let fm = FileManager.default
        let journal = try await GitOperationJournal.forRepository(at: root, git: git)
        let reconciler = GitReclaimReconciler(git: git)
        let path = GitOperationSafety.canonicalPath(worktree.path)
        try await requireNoPendingRecovery(journal, reconciler: reconciler, checkoutPath: path)

        let dirPresent = fm.fileExists(atPath: worktree.path)
        let deletesBranch = isReclaim ? deletingBranch : true
        var identity = GitOperationSafety.CheckoutIdentity(
            worktreePath: path, gitDir: "", commonDir: journal.commonDir)
        var headBefore: String?
        var originalBranch: String?
        var adminDir: String?
        if dirPresent {
            let probe: GitOperationSafety.Probe
            if isReclaim {
                probe = try await GitOperationSafety.requireSettled(worktree.path, git: git)
            } else {
                probe = await GitOperationSafety.probe(worktree.path, git: git)
            }
            if let found = probe.identity { identity.gitDir = found.gitDir }
            headBefore = probe.headOID
            originalBranch = probe.headBranch
        } else {
            do {
                adminDir = try GitOperationSafety.registeredAdminDirectory(
                    forWorktree: worktree.path, commonDir: journal.commonDir)
            } catch {
                if isReclaim {
                    throw GitOperationSafety.UnsafeCheckout(
                        path: path, blockers: [.unreadable("worktree registry: \(error)")])
                }
            }
            if let adminDir {
                let blockers = GitOperationSafety.adminStateBlockers(gitDir: adminDir)
                if isReclaim, !blockers.isEmpty {
                    throw GitOperationSafety.UnsafeCheckout(path: path, blockers: blockers)
                }
                identity.gitDir = GitOperationSafety.canonicalPath(adminDir)
                headBefore = try? await git.checked(
                    ["--git-dir=\(adminDir)", "rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
                    in: root)
            }
        }
        let tip = try await reconciler.branchTip(worktree.branch, in: root)
        // Nothing to destroy: no directory, no registration, and no branch delete owed.
        if isReclaim, !dirPresent, adminDir == nil, !(deletesBranch && tip != nil) { return }

        let opID = GitOperationJournal.newOperationID()
        // A reclaim that commits WIP learns its head only afterwards; otherwise it is known now.
        let preHead = (isReclaim && dirPresent) ? nil : headBefore
        let started = now()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: opID,
            kind: GitOperationRecord.reclaimKind, createdAt: started, updatedAt: started,
            owner: .current, commonDir: journal.commonDir,
            target: .init(
                checkout: identity, ref: "refs/heads/\(worktree.branch)", oidBefore: tip ?? "",
                originalBranch: originalBranch, originalHeadOID: headBefore),
            source: .init(checkout: identity, branch: worktree.branch, oid: tip ?? ""),
            strategy: flavor.rawValue, commitMessage: "", stash: nil, resultOID: nil, resync: nil,
            phase: .intent, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .intent, at: started)],
            reclaim: .init(
                flavor: flavor, step: .intent, repoRoot: root, worktreePath: path,
                branch: worktree.branch, deletesBranch: deletesBranch, directoryPresent: dirPresent,
                branchTip: tip,
                tipRef: tip == nil ? nil : GitOperationJournal.recoveryRef(opID, "tip"),
                headOID: preHead,
                headRef: (preHead != nil && preHead != tip)
                    ? GitOperationJournal.recoveryRef(opID, "head") : nil,
                branchTipFinal: tip, wipCommitted: false, removal: nil, note: nil)))
        let ledger = GitStashLedger(git: git)
        func pinAll() async throws {
            for pin in lease.record.reclaim?.pins ?? [] {
                try await ledger.pin(pin.oid, as: pin.ref, in: root)
            }
        }

        do {
            try lease.checkpoint(.reclaimIntent)
            try await pinAll()
            try lease.checkpoint(.reclaimPinned)
            try lease.update { $0.reclaim?.step = .pinned }

            // Commit any WIP onto the branch so the removal is non-destructive. A clean tree
            // commits nothing; `finalize(.auto)` stages everything (tracked + untracked) first.
            var headAfterWIP = preHead
            if isReclaim, dirPresent {
                try lease.update { $0.reclaim?.step = .wipIntent }
                try await finalize(worktree, commit: .auto(message: "WIP (archived worktree cleanup)"))
                try lease.checkpoint(.reclaimWIP)
                let head = try await git.checked(["rev-parse", "--verify", "HEAD^{commit}"], in: worktree.path)
                let branchNow = try await reconciler.branchTip(worktree.branch, in: root)
                try lease.update {
                    $0.reclaim?.headOID = head
                    $0.reclaim?.headRef = head == tip ? nil : GitOperationJournal.recoveryRef(opID, "head")
                    $0.reclaim?.branchTipFinal = branchNow
                    $0.reclaim?.wipCommitted = head != headBefore
                    $0.reclaim?.step = .wipCommitted
                }
                try await pinAll()
                headAfterWIP = head
            }

            // Recheck right before the removal: the checkout must still be exactly what was
            // committed and pinned, or the agent/user touched it in the meantime.
            if isReclaim {
                if dirPresent {
                    let again = await GitOperationSafety.probe(worktree.path, git: git)
                    guard again.isSettled, again.isClean, again.headOID == headAfterWIP else {
                        throw GitReclaimError.worktreeChanged(
                            "after the WIP commit" + GitOperationReconciler.describe(again))
                    }
                } else if let adminDir {
                    let blockers = GitOperationSafety.adminStateBlockers(gitDir: adminDir)
                    guard blockers.isEmpty else {
                        throw GitReclaimError.worktreeChanged(blockers.map(\.description).joined(separator: "; "))
                    }
                }
            }

            try lease.update {
                $0.reclaim?.step = .removeIntent
                $0.phase = .integrating
            }
            try lease.checkpoint(.reclaimRemoveIntent)
            var removal = "no checkout to remove"
            if isReclaim {
                if dirPresent {
                    var rm = try await git.run(["worktree", "remove", worktree.path], in: root)
                    if !rm.ok {
                        // A refused removal is not evidence that only disposable files remain:
                        // force only a checkout that is still settled, clean (so nothing but
                        // ignored files can be left) and at the committed head.
                        let again = await GitOperationSafety.probe(worktree.path, git: git)
                        guard again.isSettled, again.isClean, again.headOID == headAfterWIP else {
                            throw GitReclaimError.removalRefused(
                                rm.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                                    + GitOperationReconciler.describe(again))
                        }
                        rm = try await git.run(["worktree", "remove", "--force", worktree.path], in: root)
                    }
                    guard rm.ok, !fm.fileExists(atPath: worktree.path) else {
                        throw GitError.commandFailed(
                            command: "git worktree remove", status: rm.status, stderr: rm.stderr)
                    }
                    removal = "removed"
                } else if let adminDir {
                    // The directory is gone (deleted by hand, or an earlier pass); drop git's stale
                    // registration so neither a later `restore` nor the branch delete is blocked.
                    // Only the matched administrative directory goes: `git worktree prune` would
                    // also discard every other missing checkout's registration, and one of those
                    // may still hold an operation's state (MERGE_HEAD, rebase-merge, a lock). A
                    // locked registration stays, as `prune` leaves it, and git then refuses the
                    // branch delete.
                    let registry = (journal.commonDir as NSString).appendingPathComponent("worktrees")
                    let isDirectChild = GitOperationSafety.canonicalPathResolvingExistingPrefix(
                        (adminDir as NSString).deletingLastPathComponent)
                        == GitOperationSafety.canonicalPathResolvingExistingPrefix(registry)
                    let locked = fm.fileExists(
                        atPath: (adminDir as NSString).appendingPathComponent("locked"))
                    if isDirectChild, !locked {
                        try fm.removeItem(atPath: adminDir)
                        removal = "registration pruned"
                    } else {
                        removal = "registration kept"
                    }
                }
            } else {
                var rmArgs = ["worktree", "remove"]
                if force { rmArgs.append("--force") }
                rmArgs.append(worktree.path)
                let rm = try await git.run(rmArgs, in: root)
                if rm.ok {
                    removal = "removed"
                } else if force {
                    // The dir may already be gone; prune metadata and continue to branch delete.
                    _ = try? await git.run(["worktree", "prune"], in: root)
                    removal = "registration pruned"
                } else {
                    throw GitError.commandFailed(
                        command: "git worktree remove", status: rm.status, stderr: rm.stderr)
                }
            }
            try lease.checkpoint(.reclaimRemoved)
            try lease.update {
                $0.reclaim?.removal = removal
                $0.reclaim?.step = .removed
            }

            if deletesBranch {
                // Recheck the branch: it must still be at the commit that was pinned, or the
                // delete would discard something the pins do not hold.
                if let actual = try await reconciler.branchTip(worktree.branch, in: root) {
                    let expected = lease.record.reclaim?.branchTipFinal ?? ""
                    guard actual == expected else {
                        throw GitReclaimError.branchMoved(
                            branch: worktree.branch, expected: expected, actual: actual)
                    }
                    try await pinAll()
                    try lease.update { $0.reclaim?.step = .branchDeleteIntent }
                    try lease.checkpoint(.reclaimBranchIntent)
                    // -D for the sweep's policy and a forced discard: the branch goes whether or not
                    // its commits landed anywhere (they are pinned above); a plain discard keeps
                    // git's own merged-only check with -d.
                    let del = try await git.run(
                        ["branch", (isReclaim || force) ? "-D" : "-d", worktree.branch], in: root)
                    try lease.checkpoint(.reclaimBranchDeleted)
                    if del.ok {
                        try lease.update { $0.reclaim?.step = .branchDeleted }
                    } else if isReclaim {
                        // Typically the removal above didn't take and the branch is still checked
                        // out: throw so the sweep retries next pass.
                        throw GitError.commandFailed(
                            command: "git branch -D \(worktree.branch)", status: del.status,
                            stderr: del.stderr)
                    } else if !force {
                        throw GitError.commandFailed(
                            command: "git branch -d \(worktree.branch)", status: del.status,
                            stderr: del.stderr)
                    }
                } else if !isReclaim, !force {
                    // `git branch -d` on a branch that is not there fails; keep reporting it.
                    throw GitError.commandFailed(
                        command: "git branch -d \(worktree.branch)", status: 1,
                        stderr: "branch '\(worktree.branch)' not found")
                }
            }
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            // Settle what the repository now shows (usually: the branch still holds every pinned
            // commit, so the pins go and the record closes) and report the original failure.
            do { try await reconciler.conclude(lease) } catch let crash as GitOperationSimulatedCrash {
                lease.abandon()
                throw crash
            } catch {}
            lease.finish()
            throw error
        }
        do { try await reconciler.conclude(lease) } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        }
        lease.finish()
    }

    /// Refuse to reclaim a checkout while an earlier operation naming it is unresolved. Earlier
    /// reclaim records are settled first (proven steps finish); anything else that blocks the
    /// checkout — an integration that needs a decision, a live owner — or any journal entry that
    /// cannot be read, stops the reclaim. An unreadable journal directory is "unknown", never
    /// "nothing pending".
    private func requireNoPendingRecovery(
        _ journal: GitOperationJournal, reconciler: GitReclaimReconciler, checkoutPath: String
    ) async throws {
        var pending: [String] = []
        for settlement in await reconciler.settleAll(in: journal) {
            switch settlement {
            case .unreadable(let path, _):
                pending.append((path as NSString).lastPathComponent)
            case .ownedElsewhere(let record), .deferred(let record, _), .needsAttention(let record),
                 .foreign(let record):
                if record.blocks(checkoutPath: checkoutPath) { pending.append(record.operationID) }
            case .completed, .retained:
                break
            }
        }
        let entries: [GitOperationJournal.Entry]
        do { entries = try journal.entries() } catch {
            throw GitOperationJournalError.repositoryUnreadable(journal.directory)
        }
        for entry in entries {
            switch entry {
            case .unreadable(let path, _):
                pending.append((path as NSString).lastPathComponent)
            case .record(let record):
                if record.kind != GitOperationRecord.reclaimKind, record.blocks(checkoutPath: checkoutPath) {
                    pending.append(record.operationID)
                }
            }
        }
        guard pending.isEmpty else {
            throw GitOperationJournalError.pendingRecovery(
                operationIDs: Array(Set(pending)).sorted(), checkout: checkoutPath)
        }
    }

    /// Re-create a worktree previously reclaimed by `reclaim`: check its branch back out at the
    /// original path. A no-op if the checkout is already present.
    ///
    /// When the branch survived the reclaim — the default policy — it carries any WIP commit
    /// `reclaim` made, so the working tree returns exactly as it was (`.restored`). When the
    /// branch-deleting policy took it, there is nothing left to check out: the worktree is
    /// re-created as a fresh branch at the session's `baseSHA` so the chat is workable again,
    /// and `.recreatedFromBase` tells the caller its previous commits are not in it.
    @discardableResult
    public func restore(_ worktree: Worktree, in project: Project) async throws -> RestoreOutcome {
        guard !FileManager.default.fileExists(atPath: worktree.path) else { return .restored }
        let root = project.rootPath
        // Clear any stale "<path> is a missing but registered worktree" record left behind so
        // `worktree add` doesn't refuse the path.
        _ = try? await git.run(["worktree", "prune"], in: root)
        try FileManager.default.createDirectory(
            atPath: (worktree.path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        if try await branchExists(worktree.branch, in: project) {
            let add = try await git.run(["worktree", "add", worktree.path, worktree.branch], in: root)
            guard add.ok else {
                throw GitError.commandFailed(
                    command: "git worktree add \(worktree.path) \(worktree.branch)",
                    status: add.status, stderr: add.stderr)
            }
            return .restored
        }
        let add = try await git.run(
            ["worktree", "add", "-b", worktree.branch, worktree.path, worktree.baseSHA], in: root)
        guard add.ok else {
            throw GitError.commandFailed(
                command: "git worktree add -b \(worktree.branch) \(worktree.path) \(worktree.baseSHA)",
                status: add.status, stderr: add.stderr)
        }
        return .recreatedFromBase
    }

    // MARK: reconcile

    /// A standby's live lane of another Mac's chat (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
    /// §3.4): a linked worktree under `<worktree base>/.lanes/`, which the node creates, follows
    /// and removes itself. It has no session row here, so it is never an orphan of this Mac's.
    static func isLaneWorktreePath(_ path: String, worktreeBase: String) -> Bool {
        let lanes = (canonical(worktreeBase) as NSString).appendingPathComponent(".lanes")
        return canonical(path).hasPrefix(lanes + "/")
    }

    public func reconcile(_ project: Project, expected: [Worktree]) async throws -> [Orphan] {
        let root = project.rootPath
        let listing = try await git.checked(["worktree", "list", "--porcelain"], in: root)
        let actual = Self.parseWorktreeList(listing, excluding: Self.canonical(root))
        let expectedByPath = Dictionary(
            expected.map { (Self.canonical($0.path), $0) }, uniquingKeysWith: { a, _ in a })

        var orphans: [Orphan] = []
        for path in actual where expectedByPath[path] == nil
            && !Self.isLaneWorktreePath(path, worktreeBase: project.resolvedWorktreeBase) {
            orphans.append(Orphan(kind: .inGitNotDB, path: path, branch: nil))
        }
        for worktree in expected where !actual.contains(Self.canonical(worktree.path)) {
            orphans.append(Orphan(kind: .inDBNotGit, path: worktree.path, branch: worktree.branch))
        }
        _ = try? await git.run(["worktree", "prune"], in: root)
        return orphans
    }

    // MARK: - git helpers

    private func conflictedPaths(in cwd: String) async throws -> [String] {
        let out = try await git.checked(
            ["-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=U"], in: cwd)
        return out.split(separator: "\n").map(String.init)
    }

    private func untrackedPaths(in cwd: String) async throws -> [String] {
        let out = try await git.checked(
            ["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard"], in: cwd)
        return out.split(separator: "\n").map(String.init)
    }

    private func untrackedAddedLines(path: String, in cwd: String) async throws -> Int {
        // `git diff --no-index` exits 1 when the files differ — expected for a new file.
        let r = try await git.run(["diff", "--numstat", "--no-index", "--", "/dev/null", path], in: cwd)
        var added = 0
        for line in r.stdout.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 2)
            if cols.count == 3 { added += Int(cols[0]) ?? 0 }
        }
        return added
    }

    // MARK: - parsing (static, pure — unit-testable)

    static func parseNumstat(_ text: String) -> [String: (added: Int, removed: Int)] {
        var result: [String: (Int, Int)] = [:]
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard cols.count == 3 else { continue }
            let added = Int(cols[0]) ?? 0  // "-" (binary) → 0
            let removed = Int(cols[1]) ?? 0
            result[String(cols[2])] = (added, removed)
        }
        return result
    }

    struct NameStatusEntry { let status: FileDiff.Status; let path: String; let oldPath: String? }

    static func parseNameStatus(_ text: String) -> [NameStatusEntry] {
        var entries: [NameStatusEntry] = []
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t").map(String.init)
            guard let code = cols.first?.first else { continue }
            switch code {
            case "A": if cols.count >= 2 { entries.append(.init(status: .added, path: cols[1], oldPath: nil)) }
            case "M": if cols.count >= 2 { entries.append(.init(status: .modified, path: cols[1], oldPath: nil)) }
            case "D": if cols.count >= 2 { entries.append(.init(status: .deleted, path: cols[1], oldPath: nil)) }
            case "R": if cols.count >= 3 { entries.append(.init(status: .renamed, path: cols[2], oldPath: cols[1])) }
            case "C": if cols.count >= 3 { entries.append(.init(status: .copied, path: cols[2], oldPath: cols[1])) }
            default: break
            }
        }
        return entries
    }

    /// Paths from `git worktree list --porcelain`, excluding the main checkout.
    static func parseWorktreeList(_ text: String, excluding mainRoot: String) -> Set<String> {
        var paths: Set<String> = []
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("worktree ") else { continue }
            let path = canonical(String(line.dropFirst("worktree ".count)))
            if path != mainRoot { paths.insert(path) }
        }
        return paths
    }

    /// Maps each checked-out local branch to the worktree path holding it, from
    /// `git worktree list --porcelain`. Detached worktrees (no `branch` line) are skipped.
    static func parseWorktreeBranches(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var currentPath: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                currentPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("branch "), let path = currentPath {
                let ref = String(line.dropFirst("branch ".count))
                let branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
                result[branch] = path
            } else if line.isEmpty {
                currentPath = nil
            }
        }
        return result
    }

    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
