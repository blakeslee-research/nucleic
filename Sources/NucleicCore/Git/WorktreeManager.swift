import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaCore

// os.Logger on Darwin; HydrangeaCore's PortableLogging.swift shim elsewhere.
#if canImport(os)
import os
#endif

/// Round 6d: the worktree manager's own log lines (refused aborts).
private let gitWorktreeLog = Logger(subsystem: "com.nucleic", category: "worktree")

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
    /// H3 landing 1b (the origin pin): `pin` is the project's pinned address (nil: the project is exempt and the
    /// repository's own `origin` is used, as before). The three network requirements below take it; the forms without it
    /// (the protocol extension at the end of this file) pass nil.
    func openPullRequest(_ worktree: Worktree, draft: PullRequestDraft, githubClient: GitHubAPIClient?, pin: HostGitOriginPin?) async throws -> OpenedPullRequest
    /// Publish `worktree.branch` to its default upstream — the push ship destination
    /// (`ShipDestination.push`). Merges nothing.
    func push(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> PushOutcome
    /// Whether this worktree holds work the remote doesn't have yet — the push-mode counterpart
    /// of the `unmergedFiles` footprint, and the gate that keeps a purely conversational turn
    /// from re-pushing an unchanged branch.
    func hasUnpushedWork(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> Bool
    func discard(_ worktree: Worktree, in project: Project, force: Bool) async throws
    func reconcile(_ project: Project, expected: [Worktree]) async throws -> [Orphan]
    /// Remove ignored, generated build/dependency output from an idle linked checkout while
    /// preserving tracked files, ordinary untracked work, and unrelated ignored files. It may return normally
    /// having cleaned nothing, when the folder has no `.git` entry or git would resolve another work tree for it.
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
    // H3 landing 1b (the origin pin): there are NO forms of `openPullRequest`, `push` and `hasUnpushedWork` without a pin.
    // Every caller states its pin (`nil` only where the caller has established that the project is not governed: the
    // repository's own `origin` is then the user's), so a caller that forgot its pin does not compile.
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
        // Delta review 9 F1 (round 6d): the base must be reached from the project root without passing a link below an
        // agent-writable root, or `worktree add` would create the chat's worktree wherever the link points (another
        // project, the home folder) and the chat's container would get that folder. Its missing folders are made one by
        // one without following a link; a link refuses with M29 (`linkedFolder(.worktree)`). A base configured outside
        // the project is the user's own path: links above it are followed as before.
        try WorktreeFolders.prepare(worktreeBase)
        // The default base lives inside the repo under `.nucleic/`; exclude it locally so
        // the user's primary checkout never reports the worktrees as untracked.
        try? await excludeNucleicDir(inRepoRoot: root, worktreeBase: worktreeBase)

        let (path, branch) = try await allocate(slug: Slug.sanitize(rawSlug), base: worktreeBase, root: root)

        // Round 6e (reviews B7, C-5): the folder is made by the app inside the HELD base and git runs in it by
        // descriptor (`WorktreeFolders.addWorktree`), so a link swapped in at the base after the check changes nothing.
        // A failed add undoes its folder and registration itself, through descriptors.
        let branchOperand = try Self.operand(branch)
        let baseOperand = try Self.operand(baseSHA)
        let add: GitCommandResult
        do {
            add = try await WorktreeFolders.addWorktree(
                git: git, root: root, path: path, options: ["-b", branchOperand], commitish: [baseOperand])
        } catch {
            _ = try? await git.run(["branch", "-D", "--end-of-options", branch], in: root)
            throw error
        }
        if !add.ok {
            // Roll back any half-made artifacts so a failed create lands in `failed`
            // cleanly rather than leaking a worktree/branch (WORKTREE_MANAGER §3).
            _ = try? await git.run(["branch", "-D", "--end-of-options", branch], in: root)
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
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(pinnedSHA)^{commit}"], in: root)
            let resolved = verify.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard verify.ok, resolved == pinnedSHA else {
                throw GitError.baseResolutionFailed(ref: pinnedSHA, stderr: verify.stderr)
            }
            return pinnedSHA
        }

        let baseName = try Self.operand(base.value)
        var baseResult = try await git.run(
            ["rev-parse", "--verify", "--end-of-options", "\(baseName)^{commit}"], in: root)
        // H3 landing 1b (the origin pin): a project whose repository an agent can write has no `remote.*` or `branch.*`
        // key in its profile, so the remote list is empty there and a tracking branch would write keys the profile no
        // longer carries: the pin's own name is tried first and the new branch tracks nothing (`--no-track`).
        let sandboxedProject = HostGitOriginPinRules.governs(root: root)
        let pinName = sandboxedProject ? HostGitOriginPinRegistry.shared.pushPin(forRoot: root)?.name : nil
        if !baseResult.ok, !base.value.contains("/"),
           let remoteRef = await remoteTrackingRef(
               for: base.value, in: root, sandboxed: sandboxedProject, pinName: pinName) {
            // The base exists only as a remote-tracking branch — a fresh clone (e.g. a Nucleic
            // Control repo) has just its checked-out default branch as a local ref; every other
            // branch is only `origin/<name>`. Materialize a local branch tracking the remote so
            // this worktree's base resolves AND a later merge/autoship into the same branch
            // (also a local-ref op) works. Best-effort: re-resolve regardless of the result, so
            // a concurrent create that already made the branch still proceeds.
            _ = try? await git.run(
                ["branch", sandboxedProject ? "--no-track" : "--track", "--end-of-options", baseName, remoteRef],
                in: root)
            baseResult = try await git.run(
                ["rev-parse", "--verify", "--end-of-options", "\(baseName)^{commit}"], in: root)
        }
        guard baseResult.ok else {
            throw GitError.baseResolutionFailed(ref: base.value, stderr: baseResult.stderr)
        }
        return baseResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The remote-tracking ref (e.g. `origin/dev`) for a bare branch `name`, or nil if no remote
    /// has it. Tries `origin` first (the usual case for a clone), then any other remote. Used to
    /// recover a base branch that exists only remotely in a fresh clone.
    /// H3 landing 1b: for a `sandboxed` project (the repository is not exempt) the pin's name, when it has one, is tried
    /// first, then `origin` (a clone's own tracking refs), and the profile's remote list is not asked (it holds none).
    private func remoteTrackingRef(
        for name: String, in root: String, sandboxed: Bool = false, pinName: String? = nil
    ) async -> String? {
        var remotes: [String] = []
        if let pinName { remotes.append(pinName) }
        if !remotes.contains("origin") { remotes.append("origin") }
        if !sandboxed, let listed = try? await git.run(["remote"], in: root), listed.ok {
            for r in listed.stdout.split(whereSeparator: \.isNewline).map(String.init)
            where !r.isEmpty && !remotes.contains(r) && GitRemoteManager.validateName(r) == nil {
                remotes.append(r)
            }
        }
        for remote in remotes {
            let ref = "\(remote)/\(name)"
            if (try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], in: root))?.ok == true {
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
        // By bytes (review 10): a base whose next component starts with a combining mark is still below `.nucleic`.
        guard HostPathBytes.isInside(worktreeBase, root: nucleicDir) else { return }

        // Host-git plan 3.12.4 and H3-D109: an agent can write inside the common directory, so `info/exclude` is never
        // read or written by path (a path follows a link to `info` or `exclude`, and a read blocks on a FIFO). The
        // common directory is the location rule's, opened with the identity the rule took; `info` and `exclude` are
        // reached relative to its descriptor, without following a link. Any refusal or failure leaves the exclude file
        // as it was, silently as before (`create` calls this with `try?`; the cost is `.nucleic/` listed as untracked).
        guard case .success(.some(let location)) = HostGitLocationResolver.resolve(
                  cwd: root, args: ["rev-parse", "--git-common-dir"], callerEnvironment: [:],
                  trust: HostGitTrust.current),
              let identity = HostGitLocationResolver.identity(of: location)
        else { return }
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: identity.common)
        defer { HostGitDescriptorFiles.close(common) }
        let info = try HostGitDescriptorFiles.openOrCreateDirectory(named: "info", in: common, mode: 0o755)
        defer { HostGitDescriptorFiles.close(info) }

        let entry = ".nucleic/"
        let existing: Data
        do {
            existing = try HostGitDescriptorFiles.readRegularFile(named: "exclude", in: info, limit: 65536)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            existing = Data()
        }
        let alreadyExcluded = String(decoding: existing, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == entry }
        if alreadyExcluded { return }

        // The file's own bytes are kept as they are; only the entry is appended.
        var updated = existing
        if let last = updated.last, last != UInt8(ascii: "\n") { updated.append(UInt8(ascii: "\n")) }
        updated.append(contentsOf: Array((entry + "\n").utf8))
        try HostGitDescriptorFiles.replaceFile(named: "exclude", in: info, contents: updated)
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
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(branch)"], in: root).ok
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

        let base = try Self.operand(worktree.baseSHA)
        // Round 6d (delta review 8 F8, review 10 S3-2): both lists with `-z`, cut at NUL bytes, matched by bytes.
        let numstat = try await GitNameList.output(
            git: git, ["diff", "--numstat", "-z", "--end-of-options", base, "--"], in: worktree.path)
        let addRem = try Self.parseNumstatZ(bytes: numstat)
        let nameStatus = try await GitNameList.output(
            git: git, ["diff", "--name-status", "-z", "--find-renames", "--end-of-options", base, "--"],
            in: worktree.path)
        // Round 6i (X6h-3; H3-D178): the chat's diff view shows an honest large diff, so this read keeps up to 256 MiB (the
        // runner's default is now 64 MiB); past it the call is refused (`outputTooLarge`), never cut.
        var patch = try await git.checked(
            ["diff", "--end-of-options", base, "--"], in: worktree.path, outputLimit: 256 << 20)

        // Round 6e (review B4): read as bytes; an entry whose name is not UTF-8 is left out, the rest is shown.
        for entry in try Self.parseNameStatusZ(bytes: nameStatus) {
            let ar = addRem[HostPathBytes.PathKey(entry.path)] ?? (0, 0)
            files.append(
                FileDiff(path: entry.path, oldPath: entry.oldPath, status: entry.status,
                         added: ar.added, removed: ar.removed))
        }

        if options.includeUntracked {
            for path in try await untrackedPaths(in: worktree.path) {
                let added = try await untrackedAddedLines(path: path, in: worktree.path)
                // Round 6j (X6i-1): the untracked half of the diff view is as honest a large read as the tracked half above
                // (one big text file is shown whole), so it keeps up to 256 MiB too; past it the call is refused, never cut.
                let r = try await git.run(
                    ["diff", "--no-index", "--", "/dev/null", path], in: worktree.path, outputLimit: 256 << 20)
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
        let targetName = try Self.operand(target.value)
        // Round 6d (delta review 8 F8, review 10 S3-2): `-z` lists cut at NUL bytes; the sets are keyed by bytes, so two
        // Unicode spellings of a name stay two names, as git keeps them.
        let sinceMergeBase = try await GitNameList.names(
            git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", "\(targetName)...HEAD", "--"],
            in: worktree.path)
        let uncommitted = try await GitNameList.names(
            git: git, ["diff", "--name-only", "-z", "--no-renames", "HEAD", "--"], in: worktree.path)
        let untracked = try await untrackedPaths(in: worktree.path)
        var names: [HostPathBytes.PathKey: String] = [:]
        for name in sinceMergeBase + uncommitted + untracked { names[HostPathBytes.PathKey(name)] = name }
        let changed = Set(names.keys)
        guard !changed.isEmpty else { return [] }

        let vsTarget = try await GitNameList.names(
            git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", targetName, "--"],
            in: worktree.path)
        var differing = Set(vsTarget.map { HostPathBytes.PathKey($0) })
        differing.formUnion(untracked.map { HostPathBytes.PathKey($0) })  // untracked files have no counterpart in target

        return changed.intersection(differing).compactMap { names[$0] }.sorted()
    }

    public func shippableFiles(of worktree: Worktree, into target: GitRef) async throws -> [String] {
        let unmerged = try await unmergedFiles(of: worktree, into: target)
        // The landing's own decision (`finalizeForShip` asks the same function), so "anything to ship?" agrees with it:
        // a file a `.gitignore` re-includes, or the target once tracked, counts as work like any other edit.
        let unshippable = await ShipExclusion.landingKeptOut(
            unmerged, in: worktree.path, target: try Self.operand(target.value), git: git, env: [:])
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
        // `ls-tree` parses options with git's option parser: after `--end-of-options` a `--` is no longer consumed and
        // would be read as a path, so the paths follow the tree directly (each taken literally after the marker).
        let out = try await git.checkedSpliced(
            ["-c", "core.quotePath=false", "ls-tree", "-z", "--end-of-options", try Self.operand(ref.value)], paths,
            in: worktree.path)
        var shas: [String: String] = [:]
        // Cut at NUL bytes, not `Character`s (review 10 S2-10: a name starting with a combining mark would merge with the
        // NUL before it); the tab is the first 0x09 byte, and git quotes nothing under `-z`.
        for entry in HostPathBytes.splitAtNUL(out.utf8) {
            // "<mode> <type> <sha>\t<path>"
            guard let tab = entry.firstIndex(of: 0x09),
                  let meta = HostPathBytes.validUTF8(entry[entry.startIndex..<tab]),
                  let path = HostPathBytes.validUTF8(entry[(tab + 1)...])
            else { continue }
            let fields = meta.split(separator: " ")
            guard fields.count >= 3 else { continue }
            shas[path] = String(fields[2])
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
    /// The `.git` pointer is read by descriptor (H3, fifth delta review, section 3): an agent can
    /// replace it by a FIFO, which the probe's own read would block on for ever, stalling the
    /// reconcile loop. Unreadable is nil, as the probe answers for any `.git` it cannot read; the
    /// markers themselves are looked for with `stat` only, by the probe.
    public func operationInProgress(of worktree: Worktree) async throws -> String? {
        guard case .found(let gitDirectory) = GitOperationSafety.worktreeGitDirectory(worktree.path) else {
            return nil
        }
        return HydrangeaGitWorktreeStateProbe.operationInProgress(atGitDirectory: gitDirectory)?.rawValue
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
        // Every file read below (`.git`, `commondir`, `HEAD`, loose refs) is read by descriptor
        // (H3, fifth delta review, section 3): an agent can replace each by a FIFO (which blocked
        // this loop for ever), a link (followed out of the repository) or a huge file. Each is read
        // with `GitOperationSafety.readStateFile`'s rules at `stateLineLimit` bytes, relative to a
        // folder opened `O_NOFOLLOW`; one that exists but is not a small regular file gives nil, the
        // "always recompute" answer an unreadable file always gave.
        guard case .found(let gitDir) = GitOperationSafety.worktreeGitDirectory(worktreePath) else { return nil }
        let lineLimit = GitOperationSafety.stateLineLimit
        // Shared refs (refs/heads, packed-refs) live in the COMMON dir; a linked worktree's
        // `commondir` file points there, the main worktree's git dir is its own common dir.
        var commonDir = gitDir
        let commonPointer = GitOperationSafety.readStateFile("commondir", below: gitDir, limit: lineLimit)
        switch commonPointer {
        case .absent:
            break
        case .unreadable:
            return nil
        case .content:
            guard let pointer = commonPointer.trimmedText else { return nil }
            if !pointer.isEmpty {
                // The first byte (round 6d, review 10): `/\u{301}x` is absolute for the kernel.
                commonDir = pointer.utf8.first == HostPathBytes.slash
                    ? pointer
                    : (gitDir as NSString).appendingPathComponent(pointer)
            }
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
        // A candidate that is missing, or a folder (git's own layout when deeper refs share the
        // name), is no loose ref; one that is a link, a FIFO, over-long, not UTF-8, or a name with an
        // empty, `.` or `..` component gives nil (recompute).
        func refStamp(_ ref: String) -> String? {
            let candidates =
                ref.hasPrefix("refs/") ? [ref] : ["refs/heads/\(ref)", "refs/remotes/\(ref)"]
            for candidate in candidates {
                let read = GitOperationSafety.readStateFile(candidate, below: commonDir, limit: lineLimit)
                switch read {
                case .absent, .unreadable(EISDIR):
                    continue
                case .unreadable:
                    return nil
                case .content:
                    return read.trimmedText
                }
            }
            return "packed:" + stamp((commonDir as NSString).appendingPathComponent("packed-refs"))
        }

        guard let headContent = GitOperationSafety.readStateFile("HEAD", below: gitDir, limit: lineLimit)
            .trimmedText
        else { return nil }
        var parts: [String] = [headContent]
        if headContent.hasPrefix("ref:") {
            let ref = headContent.dropFirst("ref:".count).trimmingCharacters(in: .whitespaces)
            guard let tip = refStamp(ref) else { return nil }
            parts.append(tip)
        }
        parts.append(stamp((gitDir as NSString).appendingPathComponent("index")))
        guard let parentTip = refStamp(parentRef) else { return nil }
        parts.append(parentTip)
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
        var files = Set<HostPathBytes.PathKey>()
        var added = 0
        var removed = 0
        // Round 6d: `-z`, keyed by bytes (see `diff(of:)`).
        let numstat = try await GitNameList.output(
            git: git, ["diff", "--numstat", "-z", "--end-of-options", try Self.operand(worktree.baseSHA), "--"],
            in: worktree.path)
        for (path, ar) in try Self.parseNumstatZ(bytes: numstat) {
            files.insert(path)
            added += ar.added
            removed += ar.removed
        }
        for path in try await untrackedPaths(in: worktree.path) {
            files.insert(HostPathBytes.PathKey(path))
            added += try await untrackedAddedLines(path: path, in: worktree.path)
        }
        return DiffStat(filesChanged: files.count, added: added, removed: removed)
    }

    private func aheadBehind(of worktree: Worktree) async throws -> (behind: Int, ahead: Int) {
        let out = try await git.checked(
            ["rev-list", "--left-right", "--count", "--end-of-options", "\(try Self.operand(worktree.baseSHA))...HEAD"],
            in: worktree.path)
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
            // Staged and committed through a checked copy of the index (host-git plan, section 3.14):
            // every call that reads or writes the index below passes the copy as `GIT_INDEX_FILE`.
            let git = self.git
            let occasion = Self.commitOccasion
            // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
            let trust = HostGitTrust.current
            try await HostGitStaging.withCheckedIndex(
                workTree: worktree.path, trust: trust, dataRoot: NucleicPaths.dataRoot,
                probe: await git.inertProbe(trust: trust)
            ) { (indexPath, beforeCommit) -> Void in
                let env = ["GIT_INDEX_FILE": indexPath]
                // Round 6d (delta review 8 F2): a merge, cherry-pick, revert or rebase left unfinished in the worktree
                // refuses before anything is staged (M17); the chat's changes stay uncommitted. The commit's parent is
                // the chat's branch as it is now, at the start of the operation. Round 6e (review B1): HEAD must name
                // the chat's branch as the app's record has it (`worktree.branch`), and only that branch moves.
                try HostGitPlumbingCommit.refuseUnfinishedOperation(workTree: worktree.path, occasion: occasion)
                let head = try await HostGitPlumbingCommit.resolveExpectedHead(
                    git: git, workTree: worktree.path, expecting: .branch(worktree.branch), occasion: occasion)
                // Everything but untracked build output the repo doesn't ignore, which would otherwise
                // live on in the chat's branch and its Hydrangea history.
                // The guard is the SDK's (shared with the snapshotter), so it takes the SDK's runner;
                // it only lists and stages, which need none of the Managed Git credentials.
                try await GeneratedOutputGuard.stageAll(
                    in: worktree.path, git: HydrangeaCore.GitRunner(executable: git.executable), env: env)
                // The work tree must still be the one checked before the add (M3); otherwise no commit.
                try beforeCommit()
                try await self.commitStaged(
                    worktree, message: message, onCommit: onCommit, env: env, occasion: occasion, head: head)
            }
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
        // Staged and committed through a checked copy of the index (host-git plan, section 3.14):
        // every call that reads or writes the index below passes the copy as `GIT_INDEX_FILE`.
        let git = self.git
        // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
        let trust = HostGitTrust.current
        return try await HostGitStaging.withCheckedIndex(
            workTree: worktree.path, trust: trust, dataRoot: NucleicPaths.dataRoot,
            probe: await git.inertProbe(trust: trust)
        ) { (indexPath, beforeCommit) -> [String] in
            let env = ["GIT_INDEX_FILE": indexPath]
            // Round 6d (delta review 8 F2): as `finalize`, an unfinished operation refuses first (M17, "ship again").
            try HostGitPlumbingCommit.refuseUnfinishedOperation(workTree: worktree.path, occasion: .ship)
            // Round 6e (review B1): on the chat's branch as the app's record has it, or refused.
            let head = try await HostGitPlumbingCommit.resolveExpectedHead(
                git: git, workTree: worktree.path, expecting: .branch(worktree.branch), occasion: .ship)
            try await GeneratedOutputGuard.stageAll(
                in: worktree.path, git: HydrangeaCore.GitRunner(executable: git.executable), env: env)
            // Everything the branch would bring its target that the target never had: the index
            // against the merge base covers both what was just staged and what the agent committed
            // itself. With no merge base (an unrelated or missing target) only the new staging counts.
            let mergeBase = (try? await git.checked(
                ["merge-base", "--end-of-options", head ?? "HEAD", try Self.operand(target.value)], in: worktree.path))
                .flatMap { $0.isEmpty ? nil : $0 } ?? head ?? "HEAD"
            // Round 6d (delta review 8 F8): `-z`, cut at NUL bytes. Before, a name with a newline or a tab came back
            // quoted, and its removal below was a silent no-op; a name that is not UTF-8 now refuses the ship (round 6e:
            // decided on the bytes, the text names the entry; a name holding U+FFFD is an ordinary name).
            let added = try await GitNameList.checkedNames(
                git: git,
                ["diff", "--cached", "--name-only", "-z", "--no-renames", "--diff-filter=A", "--end-of-options",
                 mergeBase, "--"],
                in: worktree.path, env: env)
            // What the landing leaves out of the branch: the names `ShipExclusion` rejects, minus what the repository
            // says belongs (a `.gitignore` in the tree re-includes it with `!`, or the target has tracked that path
            // before), and never a key or credential name. Reads only (two `check-ignore` queries, one `log` walk per
            // chunk of candidates, and a `check-attr` for a file over the size limit; plus the `rev-parse` that finds the
            // graft file's path), inside this body like their neighbours, so under the index guard's lock; any failure of
            // any of them keeps the file out, as before. A bad target operand asks no history (the merge base above fell
            // back the same way).
            let keptOut = await ShipExclusion.landingKeptOut(
                added, in: worktree.path, target: (try? Self.operand(target.value)) ?? "", git: git, env: env)
            if !keptOut.isEmpty {
                // Index only: the files stay in the checkout, now untracked. One the agent committed
                // that is still kept out here leaves the branch in the commit below, so the target never
                // receives it (`keptOutNote` tells the user so).
                // `update-index --force-remove`, never `rm` (finding MF3 of the fifth H3 delta review):
                // `rm` checks a submodule entry by running `git status` inside the populated submodule,
                // with that submodule's own config, so its filters would run on this Mac; `update-index`
                // drops the entry and starts no git of its own. Same index as before: the checked copy
                // (`env`). The arguments after `--` are index paths, never options or patterns, and a
                // path not in the index is no error (V: the index left byte-identical to `rm --cached -q
                // --ignore-unmatch` for files, changed files and submodule entries). Batches of at most
                // 256 KiB of paths (each with its NUL and argv pointer), then by count.
                var runs: [[String]] = [[]]
                var runBytes = 0
                for path in keptOut {
                    let size = path.utf8.count + 1 + MemoryLayout<UnsafeRawPointer>.size
                    if !runs[runs.count - 1].isEmpty && runBytes + size > 256 * 1024 {
                        runs.append([])
                        runBytes = 0
                    }
                    runs[runs.count - 1].append(path)
                    runBytes += size
                }
                for run in runs {
                    try await git.checkedSpliced(
                        ["update-index", "--force-remove", "--"], run, in: worktree.path, env: env)
                }
            }
            // The work tree must still be the one checked before the add (M3); otherwise no commit.
            try beforeCommit()
            try await self.commitStaged(
                worktree, message: message, onCommit: onCommit, env: env, occasion: .ship, head: head)
            return keptOut
        }
    }

    /// Round 6d: what `finalize(.auto)` tells the user when an unfinished merge, cherry-pick, revert or rebase in the
    /// worktree refuses its commit (M17's closing words). `.turnEnd` unless the caller binds another occasion around the
    /// call (a transfer or hand-off snapshot binds `.snapshot`); `finalizeForShip` always says `.ship`.
    @TaskLocal static var commitOccasion: HostGitCommitOccasion = .turnEnd

    /// Commit whatever is staged in `worktree`, if anything. `env` carries the checked copy's
    /// `GIT_INDEX_FILE` (host-git plan, section 3.14): the commit records exactly that index's tree.
    ///
    /// Round 6d (delta review 8 F2 and (C)): by plumbing, never a porcelain `commit`, which read `MERGE_HEAD` (an
    /// agent-chosen second parent, or the only one), `CHERRY_PICK_HEAD` (another commit's author and date under the
    /// user's signature) and `MERGE_AUTOSTASH` (applied afterwards) from the worktree's git directory, which the agent
    /// writes: ``HostGitPlumbingCommit/commit(git:workTree:expecting:indexEnvironment:tree:paragraphs:commitFlags:commitEnvironment:occasion:head:)``
    /// with `head`, the commit HEAD named when the caller's operation began, as the parent and the swap's expected
    /// value. A tree equal to HEAD's is "nothing to commit", as `diff --cached --quiet` answered before: no commit and
    /// no `onCommit`. An unfinished operation throws `HostGitRefusal.operationInProgress` and posts M17; nothing is
    /// retried.
    private func commitStaged(
        _ worktree: Worktree, message: String, onCommit: (@Sendable () async -> Void)?,
        env: [String: String], occasion: HostGitCommitOccasion, head: String?
    ) async throws {
        // Commit as the Managed Git identity, signed with the configured Managed Git key. For
        // a Nucleic-managed key that means author = Nucleic, signed with that key; for a user
        // `.ssh` key it's the human's identity signed with their key when they opted in.
        // `commitConfig` also guarantees a managed-key project never falls through to the
        // host's ambient signing key — it signs with the managed key or leaves the commit
        // unsigned. Empty flags + env for `.none`/`.token`: the profile's pins of the user's own
        // signing settings then decide, as they decided for the porcelain commit
        // (`HostGitPlumbingCommit.signingArguments`).
        let (commitFlags, commitEnv, commitCleanup) = GitHubCredentialProvisioner.commitConfig()
        defer { commitCleanup() }
        // Round 6e (review B1): the swap is of `refs/heads/<worktree.branch>`, the chat's branch as the app's record
        // names it; HEAD is checked to name it, never followed. `env`'s index is the checked copy (review B2).
        let outcome = try await HostGitPlumbingCommit.commit(
            git: git, workTree: worktree.path, expecting: .branch(worktree.branch), indexEnvironment: env,
            paragraphs: [message], commitFlags: commitFlags, commitEnvironment: commitEnv, occasion: occasion,
            head: head)
        guard case .committed = outcome else { return }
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
        // Round 6e (review B10): `-z` and cut at NUL bytes (`GitPromotionSafety.worktrees`): a registered worktree whose
        // path holds a line feed can no longer forge a `branch` line and choose the folder this merge runs in. A record
        // that does not have exactly the expected fields refuses the listing (and so the integration).
        let targetCheckout = try await GitPromotionSafety.worktrees(in: root, git: git)
            .first { HostPathBytes.same($0.branch, "refs/heads/" + target.value) }?.path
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
        // Round 6e (review C, C-8): records that could not be read, failed the checks or come from a newer build are
        // counted, never named (their file names are an agent's choice).
        var unreadable = 0
        for settlement in await reconciler.reconcileAll(in: journal) {
            switch settlement {
            case .unreadable, .newerBuild:
                unreadable += 1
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
        guard pending.isEmpty, unreadable == 0 else {
            throw GitOperationJournalError.pendingRecovery(
                operationIDs: pending, checkout: mergeDir, unreadable: unreadable)
        }
        let targetProbe = try await GitOperationSafety.requireSettled(mergeDir, git: git)
        let sourceProbe = try await GitOperationSafety.requireSettled(worktree.path, git: git)
        guard let targetIdentity = targetProbe.identity, let sourceIdentity = sourceProbe.identity,
              targetIdentity.commonDir == journal.commonDir
        else { throw GitOperationJournalError.repositoryUnreadable(mergeDir) }
        // Round 6i (Z6h-5; H3-D182): `refs/heads/<name>^{commit}`, never the bare name (git resolves a tag of that name
        // first). A commit id is at most 64 hex digits, so the read is limited to 4 KiB (X6h-3).
        let sourceOID = try await git.checked(
            ["rev-parse", "--verify", "--end-of-options", "refs/heads/\(try Self.operand(worktree.branch))^{commit}"],
            in: root, outputLimit: 4096)
        // A target with no local branch yet is created by `checkout`'s remote DWIM below; its
        // pre-integration commit is journaled once it exists.
        // Round 6i (Z6h-5): read as `refs/heads/<target>^{commit}` (the target is a local branch name everywhere below).
        let targetOID = (try? await git.checked(
            ["rev-parse", "--verify", "--end-of-options", "refs/heads/\(try Self.operand(target.value))^{commit}"],
            in: root, outputLimit: 4096)) ?? ""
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
                    // No `--end-of-options`: `checkout` takes it only from git 2.44.0; `operand` refuses a leading `-`.
                    try await git.checked(["checkout", try Self.operand(target.value)], in: mergeDir)
                    try lease.advance(to: .checkedOut)
                    try lease.checkpoint(.checkedOut)
                }
            }
            // The commit the integration starts from, as the checkout now has it: what recovery
            // compares against to tell "nothing landed" from "landed" from "someone else moved it".
            // Round 6e (review B1): read from `refs/heads/<target>` itself, after checking that the checkout's HEAD
            // names exactly that branch (the app's own `target`, never HEAD's word): a HEAD an agent re-pointed at
            // another branch refuses here (M17b), before anything is merged.
            guard let base = try await HostGitPlumbingCommit.resolveExpectedHead(
                git: git, workTree: mergeDir, expecting: .branch(target.value), occasion: .ship)
            else {
                throw GitError.commandFailed(
                    command: "git rev-parse --verify HEAD^{commit}", status: 128, stderr: "the target branch names no commit")
            }
            try lease.update {
                $0.target.oidBefore = base
                $0.phase = .integrating
            }

            // How a stopped integration is undone.
            enum Undo { case appMerge, squash, rebase }
            // Undo the stopped integration, then let the reconciler prove the rollback and
            // restore the stash — the same code that finishes it after a kill.
            func conflicted(in cwd: String, undo: Undo) async throws -> IntegrationResult {
                let conflicts = try await conflictedPaths(in: cwd)
                try lease.update {
                    $0.phase = .rollingBack
                    $0.outcome = .conflicted
                }
                switch undo {
                case .appMerge:
                    // Round 6e (review B5): this merge is the app's own, so it is ended with `reset --merge`, which
                    // stores an autostash (planted or not) in the stash list and never applies it; the target is never
                    // left mid-merge for that reason. Not retried; the reconciler below proves the result.
                    _ = try? await HostGitPlumbingCommit.endAppMerge(git: git, in: cwd)
                case .squash:
                    _ = try? await git.run(["reset", "--merge", "HEAD"], in: cwd)
                case .rebase:
                    // Round 6d (delta review 8 F1): a rebase has no abort that only stores its autostash: one the runner
                    // refuses is not retried here; the reconciler's own abort below meets the same refusal and leaves the
                    // record for the user (M16b, `HostGitAutostashKept`).
                    _ = try? await HostGitPlumbingCommit.abort(git: git, ["rebase", "--abort"], in: cwd)
                }
                if strategy == .squash { Self.removeSquashMessage(in: targetIdentity.gitDir) }
                _ = try await reconciler.settle(lease)
                return .conflicted(conflicts.map(ConflictedPath.init))
            }

            // Round 6g (review RD, RD6f-4; H3-D143): the commit the integration reports, from the check after the porcelain
            // call (or the squash's own plumbing commit), never `rev-parse HEAD`: HEAD is what an agent re-points.
            var landed: String?
            // Round 6i (Z6h-6; H3-D182): true only for a commit THIS call created (the squash's own commit, or a merge
            // commit whose parents are exactly `[base, sourceOID]`); the rebase and fast-forward arms never set it. The
            // "signed commit" note is posted only then: a commit an agent made (it can carry a `gpgsig` header too) is
            // not vouched for.
            var createdByThisCall = false
            /// Round 6g: the check after a porcelain call that git reported done. When it refuses, the journal says so
            /// (`attention`, `.needsAttention`: terminal, so the catch's `settle` keeps it and the recovery list offers
            /// Acknowledge) and the refusal is thrown; nothing is undone (a merge that landed on another branch cannot be
            /// undone safely). Round 6h (Z6g-19): `journaled: true`, so M17c says the ship stays in the recovery list.
            func checkedOutcome(
                in workTree: String, expecting: HostGitPlumbingCommit.ExpectedHead,
                rule: HostGitPlumbingCommit.PorcelainOutcome
            ) async throws -> String {
                do {
                    return try await HostGitPlumbingCommit.requireExpectedOutcome(
                        git: git, workTree: workTree, expecting: expecting, occasion: .ship, rule: rule,
                        journaled: true)
                } catch let refusal as HostGitUnexpectedHead {
                    try? lease.update {
                        $0.attention = .init(reason: HostGitUnexpectedHead.attentionReason, phase: $0.phase)
                        $0.phase = .needsAttention
                    }
                    throw refusal
                }
            }
            switch strategy {
            case .merge:
                // Round 6f (review RB, RB-2; H3-D131): HEAD is read again right before the porcelain merge, which follows
                // it: the target's checkout must still be on the target branch. Round 6g (RD6f-4): that check runs INSIDE
                // the checked-index wrapper, after its lock (`check:`). A refusal (`HostGitUnexpectedHead`, M17) is handled
                // like the one at `resolveExpectedHead` above: the lease is `.integrating`, the catch below settles it,
                // nothing was merged.
                // A source the target already holds makes git's merge "Already up to date" (no commit): then the target
                // may stay at `base`; otherwise it must have moved past it.
                // Round 6h (review Z, Z6g-10; H3-D161): the operand is the journaled `sourceOID`, the commit the app read,
                // never the chat's branch name, which git would resolve again while it runs (an agent commit or a moved
                // branch in between would land something the journal does not name). The message stays the app's own
                // (`-m`), so history reads as before. With merge by id, "already up to date" is the honest outcome when
                // the target holds `sourceOID`, and the report (`landed` = the target's tip, which contains it) is true.
                let alreadyMerged = try await git.run(
                    ["merge-base", "--is-ancestor", "--end-of-options", sourceOID, base], in: mergeDir).status == 0
                let merge = try await mergeOnCheckedIndex(
                    commitFlags + [
                        "merge", "--no-ff", "-m", commitMessage, "--end-of-options", try Self.operand(sourceOID),
                    ],
                    in: mergeDir, env: commitEnv,
                    check: (site: "integrate.merge",
                            expecting: HostGitPlumbingCommit.ExpectedHead.branch(target.value),
                            occasion: HostGitCommitOccasion.ship))
                try lease.checkpoint(.integrationApplied)
                if !merge.ok { return try await conflicted(in: mergeDir, undo: .appMerge) }
                // Round 6g (RD6f-4): the target branch holds the chat's journaled tip, and HEAD still names it.
                landed = try await checkedOutcome(
                    in: mergeDir, expecting: .branch(target.value),
                    rule: .contains(sourceOID, notEqual: alreadyMerged ? nil : base))
                // Round 6i (Z6h-6): this call made the commit only when its parents are exactly `[base, sourceOID]`, in
                // that order (a commit `merge --no-ff` made); asked only when a note could be posted. A failed read
                // leaves it false (no note).
                if onSigned != nil, let tip = landed,
                   let parents = try? await git.checked(
                       ["rev-list", "--parents", "-n", "1", "--end-of-options", tip], in: mergeDir, outputLimit: 4096)
                {
                    let words = parents.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
                    createdByThisCall = words.count == 3 && HostPathBytes.same(words[0], tip)
                        && HostPathBytes.same(words[1], base) && HostPathBytes.same(words[2], sourceOID)
                }

            case .squash:
                // Round 6e (review B2): the squash's tree is written INSIDE the checked-index wrapper, from the copy
                // that holds exactly what the squash staged (only the app writes it; its cache-tree was dropped when it
                // was checked), so an agent that rewrites the real index, or forges a cache-tree in it, after the
                // write-back changes nothing in the commit.
                // Round 6h (Z6g-10; H3-D161): the operand is the journaled `sourceOID`, not the branch name. `SQUASH_MSG`
                // still lists every squashed commit by id (the reconciler's proof looks for `sourceOID` there).
                let squashed = try await mergeOnCheckedIndex(
                    ["merge", "--squash", "--end-of-options", try Self.operand(sourceOID)], in: mergeDir,
                    writingTree: true)
                let merge = squashed.result
                try lease.checkpoint(.squashStaged)
                // `--squash` sets no MERGE_HEAD, so `git merge --abort` can't undo a conflicted
                // squash. `reset --merge` is its inverse here (it is what `merge --abort` runs):
                // the tree was clean before the squash, so it undoes exactly what the squash
                // staged — and refuses, rather than discarding, anything it can't account for.
                if !merge.ok { return try await conflicted(in: mergeDir, undo: .squash) }
                guard let tree = squashed.tree else {
                    throw GitError.commandFailed(command: "git write-tree", status: 128, stderr: "the squash wrote no tree")
                }
                // --squash stages without committing; commit unless the branch was a no-op.
                // Round 6d (delta review 8 F3): by plumbing, with `base` (the target branch when the integration began)
                // as the parent and the swap's expected value: a `MERGE_HEAD` or `CHERRY_PICK_HEAD` planted between the
                // squash and the commit no longer adds a parent or changes the author; it refuses (M17), and the
                // integration rolls back as for any failure. Round 6e: the tree is the copy's (above), and the swap is of
                // `refs/heads/<target>` (review B1). The real index already holds the copy's entries (the wrapper wrote
                // it back), so after the commit it matches the new HEAD, as after porcelain's commit.
                // Round 6g (RD6f-4): the integration reports the commit the plumbing made (or `base`, unchanged, for a
                // squash that staged nothing); the swap was of `refs/heads/<target>` itself.
                let squashCommit = try await HostGitPlumbingCommit.commit(
                    git: git, workTree: mergeDir, expecting: .branch(target.value), indexEnvironment: [:], tree: tree,
                    paragraphs: [commitMessage], commitFlags: commitFlags, commitEnvironment: commitEnv,
                    occasion: .ship, head: base)
                switch squashCommit {
                case .committed(let id):
                    landed = id
                    createdByThisCall = true  // Round 6i (Z6h-6): the squash's own plumbing commit
                case .unchanged: landed = base
                }
                // SQUASH_MSG reads as a pending squash. Porcelain `commit` removed it; plumbing writes none and removes
                // none, so it goes here after a commit as after a no-op squash.
                Self.removeSquashMessage(in: targetIdentity.gitDir)
                try lease.checkpoint(.integrationApplied)

            case .rebase:
                // Replay the session branch onto target (linear history), then
                // fast-forward the (clean, checked-out) target to it. The replayed commits are
                // re-created here, so the commit config makes them carry the Managed Git signature
                // (and, for a managed key, its committer identity — git's default merge-backend
                // rebase honors both commit.gpgsign and the `-c user.*` overrides).
                // Round 6f (review RB, RB-2; H3-D131): HEAD is read again right before each porcelain call that follows
                // it: the chat's worktree must still be on the chat's branch before the rebase, and the target's
                // checkout on the target branch before the fast-forward. A refusal is handled as at the merge above.
                // Round 6g (RD6f-4): these two calls run outside any wrapper, so their pre-checks stay here; after each
                // call that git reported done, `checkedOutcome` checks which branch moved.
                HostGitPlumbingCommit.porcelainSiteReached("integrate.rebase", workTree: worktree.path)  // tests only (seam)
                try await HostGitPlumbingCommit.requireExpectedHead(
                    git: git, workTree: worktree.path, expecting: .branch(worktree.branch), occasion: .ship)
                HostGitPlumbingCommit.porcelainCheckPassed("integrate.rebase", workTree: worktree.path)  // tests only
                // Round 6i (Z6h-2; H3-D182): the chat's branch must still name the commit the journal recorded as the
                // source (`sourceOID`) right before the rebase: a chat branch an agent moved since the journal began
                // would otherwise be rebased and landed as if it were the chat's work.
                // Round 6j (Z6i-3, T6i-4; H3-D196): nothing was run, so the record is left `.integrating`: the outer `catch`
                // settles it (the target is still at `oidBefore`: rolled back, the target's set-aside changes restored,
                // nothing blocked) and the ship is refused with `HostGitChatBranchMoved`.
                let chatNow = try await git.checked(
                    ["rev-parse", "--verify", "--end-of-options", "refs/heads/\(try Self.operand(worktree.branch))^{commit}"],
                    in: worktree.path, outputLimit: 4096)
                guard HostPathBytes.same(chatNow, sourceOID) else { throw HostGitChatBranchMoved() }
                // Round 6h (Z6g-10; H3-D161): onto `base`, the target's commit `resolveExpectedHead` read above, never the
                // target branch's name (a target moved meanwhile would change what the chat is rebased onto).
                // Round 6i (X6h-3): git cuts a subject at 4 KiB, so honest output (a few lines of progress) stays far below
                // 1 MiB; a write, so a flood is drained to its end and then refused (`outputTooLarge`), never killed.
                let rebase = try await git.run(
                    commitFlags + ["rebase", "--end-of-options", try Self.operand(base)],
                    in: worktree.path, env: commitEnv, outputLimit: 1 << 20)
                if !rebase.ok { return try await conflicted(in: worktree.path, undo: .rebase) }
                // The chat's branch now holds the target's commit, and the chat's HEAD still names it. Round 6i (Z6h-2): the
                // tip this check read from `refs/heads/<chat>` IS what the fast-forward below lands: it is never read a
                // second time by name (an `update-ref` in between would have landed any commit).
                let chatTip = try await checkedOutcome(
                    in: worktree.path, expecting: .branch(worktree.branch), rule: .contains(base, notEqual: nil))
                HostGitPlumbingCommit.porcelainSiteReached("integrate.fastForward", workTree: mergeDir)  // tests only (seam)
                try await HostGitPlumbingCommit.requireExpectedHead(
                    git: git, workTree: mergeDir, expecting: .branch(target.value), occasion: .ship)
                HostGitPlumbingCommit.porcelainCheckPassed("integrate.fastForward", workTree: mergeDir)  // tests only
                // Round 6h (Z6g-10; H3-D161): to `chatTip`, the commit the after-rebase check confirmed, never the chat's
                // branch name: a commit an agent adds to the chat's branch after that read is not landed (and no longer
                // refuses the ship with a false cause). The failure text names the branch for the log only.
                let ff = try await git.run(
                    ["merge", "--ff-only", "--end-of-options", try Self.operand(chatTip)], in: mergeDir)
                guard ff.ok else {
                    throw GitError.commandFailed(
                        command: "git merge --ff-only \(worktree.branch)", status: ff.status, stderr: ff.stderr)
                }
                try lease.checkpoint(.integrationApplied)
                // The target branch is exactly the chat's tip, and the target checkout's HEAD still names it.
                landed = try await checkedOutcome(
                    in: mergeDir, expecting: .branch(target.value), rule: .equals(chatTip))
            }

            // Round 6g (RD6f-4): every arm that reaches here set `landed`; nil would mean an arm lost its check.
            guard let head = landed else {
                throw GitError.commandFailed(
                    command: "git merge", status: 128, stderr: "the integration recorded no resulting commit")
            }
            try lease.update {
                $0.resultOID = head
                $0.phase = .integrated
                $0.outcome = .clean
            }
            try lease.checkpoint(.resultReceipt)
            // Surface commit signing as a transcript note: when the host has signing configured
            // (`commit.gpgsign` + a usable GPG/SSH key) git records a signature on the commit this
            // integration just created, so callers can report that the shipped commit was signed.
            // Round 6i (Z6h-6; H3-D182): only for a commit this call created (`createdByThisCall`), never the rebase arm's.
            if let onSigned, createdByThisCall, await commitIsSigned(head, in: mergeDir) { await onSigned(head) }
            // The session's work now lives in `target`, but the session's own branch still
            // forks from the pre-merge base — so its next turn would start out of date with
            // (and behind) what it just shipped. Pull the freshly-updated target back into the
            // session branch in its own worktree so it stays in sync for future edits. Before the
            // restoration: it touches only the session worktree, and leaves the restoration as
            // the operation's last step.
            await resyncBranch(worktree, with: target, landed: head, onSync: onSync, lease: lease)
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

    /// Round 6h (audit AU-3; H3-D172): `SQUASH_MSG` is removed through a descriptor of the git folder, which is opened and
    /// held by `WorktreeFolders.open(_, creating: false)` (no link below an agent-writable root at any component, walked
    /// from `/` following no link), then `unlinkat(…, "SQUASH_MSG", 0)` relative to it: a `.git` (or any folder above it)
    /// swapped for a link no longer removes another repository's `SQUASH_MSG`, and a link at the name itself is removed as
    /// an entry, never followed. A missing file is fine; any other failure is logged (best-effort, as before). Static and
    /// internal (round 6g: a private instance method; it reads no state of the manager) so a test can call it with a git
    /// folder it built.
    static func removeSquashMessage(in gitDir: String) {
        #if os(Windows)
        try? FileManager.default.removeItem(
            atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))
        #else
        let held: HostGitHeldDirectory
        do {
            held = try WorktreeFolders.open(gitDir, creating: false)
        } catch {
            gitWorktreeLog.notice("SQUASH_MSG kept: the git folder did not open link-free")
            return
        }
        let code: Int32 = withExtendedLifetime(held) { unlinkat(held.descriptor, "SQUASH_MSG", 0) == 0 ? 0 : errno }
        if code != 0, code != ENOENT {
            gitWorktreeLog.notice("SQUASH_MSG not removed errno=\(Int(code), privacy: .public)")
        }
        #endif
    }

    /// Whether the commit at `ref` carries a recorded signature — detected from the presence of a
    /// `gpgsig` header on the raw commit object (`git cat-file commit`). This is deliberately *not*
    /// git's `%G?`/`%GG` verification placeholders: those report the *verification* result, which
    /// for an SSH signature collapses to "no signature" (`%G?` → "N", `%GG` → empty) whenever no
    /// `gpg.ssh.allowedSignersFile` is configured — the common case on a dev host — so a genuinely
    /// signed commit gets misreported as unsigned. Reading the stored signature header instead
    /// depends on no verifier the host may not have set up. Best-effort — a failed query reports
    /// "unsigned" rather than throwing, so a missing signing note can't fail a good integration.
    ///
    /// Round 6h (6h-wiring-B, item 3): the object is read with a 1 MiB limit (`outputLimit`), not the runner's
    /// default, so a commit an agent wrote with a huge message cannot make this note cost 256 MiB. Past the limit the
    /// runner kills git and throws (`HostGitRefusal.outputTooLarge`); it never returns a cut output, so a signature header
    /// is never half-seen: such a commit reads as "unsigned", like any failed read. The answer only decides whether the
    /// "signed commit" note is posted (`integrate`'s `onSigned`, the transcript note of autoship); nothing else depends on
    /// it, so a failure keeps mapping to "unsigned".
    ///
    /// Round 6i (Z6h-6): internal (was private) so a test can ask it directly: `integrate` calls it only for a commit it
    /// created (`createdByThisCall`), and the 1 MiB limit is proved on this function, not on an arm that never signs.
    func commitIsSigned(_ ref: String, in cwd: String) async -> Bool {
        guard let result = try? await git.run(
                  ["cat-file", "commit", "--end-of-options", try Self.operand(ref)], in: cwd,
                  outputLimit: 1 << 20),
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
        // On a checked copy of the index (host-git plan, section 3.14; review 5, M2): the runner's submodule gate reads
        // the very file git then reads, which only the app writes; the wrapper writes the result back into the index.
        let runner = self.git
        // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
        let trust = HostGitTrust.current
        let push = try await HostGitStaging.withCheckedIndex(
            workTree: cwd, trust: trust, dataRoot: NucleicPaths.dataRoot,
            probe: await runner.inertProbe(trust: trust)
        ) { (indexPath, _) -> GitCommandResult in
            // With every gitlink of the copy marked `skip-worktree` for the push (`HostGitGitlinkShield`), the stash's
            // comparison of the work tree never enters a populated submodule; the stash gate admits it only then.
            try await runner.withGitlinksShielded(in: cwd, indexPath: indexPath) { () async throws -> GitCommandResult in
                try await runner.run(
                    ["stash", "push", "--include-untracked", "-m", message], in: cwd, env: ["GIT_INDEX_FILE": indexPath])
            }
        }
        try lease.checkpoint(.stashCreated)

        let ledger = GitStashLedger(git: git)
        let labelled = try await ledger.entries(labelled: message, in: cwd)
        guard labelled.count == 1, let oid = labelled.first?.oid else {
            throw GitError.commandFailed(
                command: "git stash push", status: push.status,
                stderr: labelled.isEmpty ? push.stderr : "\(labelled.count) stashes carry \(operationID)")
        }
        let parent = try await git.checked(
            ["rev-parse", "--verify", "--end-of-options", "\(try Self.operand(oid))^1"], in: cwd)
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
    ///
    /// Round 6h (review Z, Z6g-10 and Z6g-11; H3-D161, H3-D162): the merge names `merged`, the target commit read (and
    /// journaled) before it, never the target's name, with git's usual message given by `-m` (`Merge branch '<target>'`).
    /// When the check after the merge refuses (the chat's HEAD or branch changed while git ran), the resync records
    /// NOTHING in the ship's journal: one log line and M17c (posted by the check, not journaled), and the record still
    /// advances to `.resynced`, so the integration's `settle` restores the set-aside changes of the target checkout as for
    /// any ship. The ship's own merge was checked on its own; the resync acts only on the chat's worktree.
    ///
    /// Round 6i (Z6h-5; H3-D182): `landed` is the commit the ship's check confirmed on the target (`integrate`'s `head`),
    /// and it is what the chat merges (`merged`): the target's name is never read again after the ship (a tag of that
    /// name, or a target an agent moved, would change what the chat takes in). Round 6i (Z6h-3, Z6h-10; H3-D183): a merge
    /// already in progress in the chat's worktree is the agent's own and is never ended here; a failed merge is ended only
    /// when the look before it found no `MERGE_HEAD` and one is there now, and a non-zero result is logged.
    private func resyncBranch(
        _ worktree: Worktree, with target: GitRef, landed: String,
        onSync: (@Sendable () async -> Void)?, lease: GitOperationLease
    ) async {
        let probe = await GitOperationSafety.probe(worktree.path, git: git)
        let merged = landed
        guard probe.isSettled, let before = probe.headOID,
              (try? lease.update({
                  $0.resync = .init(headBefore: before, mergedOID: merged)
                  $0.phase = .resyncing
              })) != nil
        else {
            try? lease.advance(to: .resynced)
            return
        }
        // Round 6h (Z6g-11; H3-D162): every way out of here advances the record to `.resynced` (the restoration follows in
        // the integration's `settle`); the resync never leaves the record terminal.
        defer { try? lease.advance(to: .resynced) }
        // Round 6f (review RB, RB-2; H3-D131): HEAD is read again right before the porcelain merge, which follows it: it
        // must still name the chat's own branch, as the app's record gives it. A refusal skips the resync, like any
        // failure of this best-effort step (the ship has landed; the chat's branch stays where it was). Round 6g (RD6f-4):
        // that check runs INSIDE the checked-index wrapper, after its lock (`check:`).
        // Round 6h (Z6g-10): the operand is `merged`, the id journaled above; the message is git's default wording for
        // the target's name, without git's " into <branch>" suffix.
        var merge: GitCommandResult?
        // Round 6i (Z6h-3; H3-D183): the look before the merge. `probe.isSettled` already refused a merge in progress, so
        // this is the backstop: only a `false` here lets the failure branch end a merge.
        let mergeHeadBefore = HostGitPlumbingCommit.operationMarkers(workTree: worktree.path)?.markers.mergeHead
        do {
            merge = try await mergeOnCheckedIndex(
                ["merge", "--no-edit", "-m", "Merge branch '\(target.value)'", "--end-of-options",
                 try Self.operand(merged)], in: worktree.path,
                check: (site: "resyncBranch",
                        expecting: HostGitPlumbingCommit.ExpectedHead.branch(worktree.branch),
                        occasion: HostGitCommitOccasion.ship))
        } catch is HostGitUnexpectedHead {
            gitWorktreeLog.notice("resync skipped (the chat's HEAD is not its branch)")
            return
        } catch {
            merge = nil
        }
        guard merge?.ok == true else {
            // Round 6e (review B5): the merge this call started is ended with `reset --merge` (only when `MERGE_HEAD` is
            // there): an autostash beside it is stored in the stash list, never applied, so the chat's worktree is not
            // left mid-merge for it. The agent's unstaged changes the merge did not touch stay, as with `merge --abort`
            // (V 2.47.3). Not retried; the resync stays best-effort.
            // Round 6i (Z6h-3; H3-D183): only when the look before the merge found NO `MERGE_HEAD` and one is there now
            // (this call's own merge); an agent's own merge in progress is never ended. Round 6i (Z6h-10): a non-zero
            // result of the ending is logged (the status only).
            if mergeHeadBefore == false,
               HostGitPlumbingCommit.operationMarkers(workTree: worktree.path)?.markers.mergeHead == true
            {
                do {
                    if let ended = try await HostGitPlumbingCommit.endAppMerge(git: git, in: worktree.path), !ended.ok {
                        gitWorktreeLog.notice("resync merge not ended status=\(Int(ended.status), privacy: .public)")
                    }
                } catch {
                    gitWorktreeLog.notice("resync merge not ended why=\(String(describing: error), privacy: .public)")
                }
            }
            return
        }
        // Round 6g (review RD, RD6f-4; H3-D143): after the merge git reported done, the chat's branch must hold the target's
        // commit and the chat's HEAD must still name it. Otherwise git may have merged into another branch: M17c is posted
        // by the check, and nothing is undone. The ship itself has landed, so the integration still reports it.
        // Round 6h (Z6g-11; H3-D162): the refusal is NOT recorded in the ship's journal (before, `.needsAttention` here
        // was terminal, so `settle` never restored the set-aside changes while the ship reported success); the `defer`
        // advances to `.resynced` and the restoration runs as for any ship. Not journaled, so M17c says nothing of the
        // recovery list (`journaled` keeps its default).
        let after: String
        do {
            after = try await HostGitPlumbingCommit.requireExpectedOutcome(
                git: git, workTree: worktree.path, expecting: .branch(worktree.branch), occasion: .ship,
                rule: .contains(merged, notEqual: nil))
        } catch is HostGitUnexpectedHead {
            gitWorktreeLog.notice("resync: the chat's HEAD changed while git merged; not recorded (the ship landed)")
            return
        } catch {
            gitWorktreeLog.notice("resync result not confirmed (the chat's branch could not be read)")
            return
        }
        if after != before {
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
    ///
    /// H3 landing 1b (the origin pin): with a `pin` (the project's repository is not exempt) the repository identity comes
    /// from the pin's address and the push goes to it by address (`HostGitOriginPinArguments.push`, no upstream written);
    /// `gh pr create` is told its repository with `--repo`, since the profile shows it no remote. Without a pin (an exempt
    /// project) this is the `origin` flow it always was.
    public func openPullRequest(
        _ worktree: Worktree, draft: PullRequestDraft, githubClient: GitHubAPIClient? = nil, pin: HostGitOriginPin?
    ) async throws -> OpenedPullRequest {
        // Pin the push to the app's configured Managed Git credential (e.g. the Nucleic-managed key)
        // so the host's ssh uses it instead of falling back to — or prompting the keychain for — the
        // user's personal ~/.ssh keys. Applied to **every** origin, not just github.com: Managed Git
        // is the one git identity. A no-op when no Managed Git credential is configured.
        let (pushEnv, cleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { cleanup() }
        let remoteURL: String
        if let pin {
            remoteURL = pin.fetchURL
        } else {
            remoteURL = (try? await git.checked(["remote", "get-url", "origin"], in: worktree.path, env: pushEnv))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        guard let repoID = GitHubRepoID.from(remoteURL: remoteURL),
              repoID.kind.supportsGitHubAPI
        else {
            // Neither the structured API (needs an owner/name) nor `gh pr create` (GitHub-only) can
            // do anything useful with an unsupported or unresolvable remote — fail fast and typed
            // rather than letting `gh` produce an opaque shell error. Checked *before* the push so a
            // non-GitHub remote is never pushed to by a flow that cannot finish.
            // H3 round 6e (finding D, wiring step): the error's text ("Not a GitHub repository: …") is shown and may be
            // logged, so it carries the credential-free form (`ProjectDescriptor.publishableCloneURL`: no user-info,
            // password, query or fragment), or just "origin" when there is none, never the raw URL.
            throw GitHubAPIError.invalidRepoRemote(ProjectDescriptor.publishableCloneURL(remoteURL) ?? "origin")
        }
        // Network push: allow honest slowness (large pack, slow link) beyond the local-op bound.
        if let pin {
            let branch = try Self.operand(worktree.branch)
            let result = try await git.run(
                HostGitOriginPinArguments.push(pin, source: branch, branch: branch),
                in: worktree.path, env: pushEnv, timeout: 600)
            guard result.ok else {
                // The command names the pin's name, never its address.
                throw GitError.commandFailed(
                    command: "git push \(pin.name) \(worktree.branch)", status: result.status,
                    stderr: result.stderr.isEmpty ? result.stdout : result.stderr)
            }
            await recordPushedRef(branch: branch, commit: "HEAD", in: worktree)
        } else {
            try await git.checked(
                ["push", "-u", "--end-of-options", "origin", try Self.operand(worktree.branch)],
                in: worktree.path, env: pushEnv, timeout: 600)
        }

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
        // The profile shows `gh` no remote for a project that is not exempt, so the repository comes from the pin
        // (`repoID`'s host is github.com here: `supportsGitHubAPI` was checked above).
        if pin != nil { args += ["--repo", repoID.fullName] }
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
    /// Pushes `HEAD` to the remote of the branch's configured upstream when it has one (else `origin`), else sets one up
    /// (`push -u origin <branch>`), so the first ship establishes tracking. Round 6f (review RC, RC-2 (a); H3-D132): the
    /// destination is ALWAYS the remote branch with the chat's own name (`refs/heads/<worktree.branch>`): the upstream's
    /// branch comes from the repository's config, which the agent writes, and an upstream naming another branch
    /// (`branch.<chat>.merge=refs/heads/main`) used to make this push move that branch (the user's `main`, say). An
    /// upstream whose branch is not the chat's own is re-pointed by `-u`, as no upstream at all is set up. Uses the same
    /// Managed Git transport env as `openPullRequest`, and the same generous network timeout — the local-op bound is far
    /// too tight for an honest first push of a large pack.
    ///
    /// A rejected push is returned, never worked around: a non-fast-forward means the remote branch
    /// moved (another machine, a rewritten history), and force-pushing that away is not a decision
    /// autoship gets to make silently.
    ///
    /// H3 landing 1b (the origin pin): with a `pin` (the project's repository is not exempt) nothing of this comes from
    /// the repository: the push goes to the pin's address by address (`HostGitOriginPinArguments.push`, to the chat's own
    /// branch name, never with `-u`), "already published" is asked of the same address, and the tracking ref
    /// `refs/remotes/<pin name>/<branch>` is written by `update-ref` after a successful push (the only upstream record
    /// there is, D-9). The outcome and the error command name the pin's name, never its address.
    public func push(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> PushOutcome {
        let (pushEnv, cleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { cleanup() }

        let head = try await git.checked(["rev-parse", "HEAD"], in: worktree.path)
        if let pin {
            let branch = try Self.operand(worktree.branch)
            if let published = try await remoteSHA(of: branch, pin: pin, in: worktree, env: pushEnv), published == head {
                await recordPushedRef(branch: branch, commit: head, in: worktree)
                return .upToDate(remote: pin.name, branch: branch, commit: head)
            }
            let result = try await git.run(
                HostGitOriginPinArguments.push(pin, source: "HEAD", branch: branch),
                in: worktree.path, env: pushEnv, timeout: 600)
            guard result.ok else {
                let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = stderr.isEmpty ? result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : stderr
                let lowered = combined.lowercased()
                if lowered.contains("rejected") || lowered.contains("non-fast-forward") { return .rejected(combined) }
                throw GitError.commandFailed(
                    command: "git push \(pin.name) \(worktree.branch)", status: result.status, stderr: combined)
            }
            await recordPushedRef(branch: branch, commit: head, in: worktree)
            return .pushed(remote: pin.name, branch: branch, commit: head)
        }
        let upstream = try await configuredUpstream(of: worktree, env: pushEnv)
        let remote = upstream?.remote ?? "origin"
        // Round 6f (RC-2 (a)): never `upstream?.branch`: the destination is the chat's own branch name, by bytes.
        let remoteBranch = worktree.branch
        let tracksOwnBranch = upstream.map { HostPathBytes.same($0.branch, worktree.branch) } ?? false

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
        // `-u` when there is no upstream, or its branch is not the chat's own (RC-2 (a)): the tracking then follows the
        // branch this push writes.
        if !tracksOwnBranch { args.append("-u") }
        args += ["--end-of-options", try Self.operand(remote), "HEAD:refs/heads/\(remoteBranch)"]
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

    /// B5: the branch tips (`<worktree path> <branch> <commit>`) the pin's `ls-remote` was already asked for by
    /// `hasUnpushedWork`, in memory (the app has one manager): the same tip is not asked about twice.
    private var pinTipsAsked: Set<String> = []

    /// Whether the session has anything the remote doesn't already have: uncommitted work
    /// (which ship would commit), or committed work not yet on the upstream.
    ///
    /// The comparison is against the *remote-tracking* ref when the branch has an upstream of its own name, and
    /// against `baseSHA` when it doesn't (an unpublished branch with commits on it has unpushed
    /// work by definition; round 6f, RC-2 (a): an upstream naming another branch counts as none). Deliberately cheap
    /// and local — no fetch — matching `unmergedFiles`, which this stands in for on the push path.
    ///
    /// H3 landing 1b (the origin pin, F8): with a `pin` the comparison is with the app's own record
    /// `refs/nucleic/pin-pushed/<branch>` (written by this app after its own successful push or pinned fetch; never by the
    /// repository's own remotes, so the repository's `origin` moving `refs/remotes/origin/<branch>` cannot make a branch look
    /// pushed). A branch with no such record (pushed before this change) asks the pin once (`ls-remote`) and records the
    /// answer when the commit is here; when the pin cannot be reached the comparison is with `baseSHA`. The repository's
    /// `branch.*` keys say nothing for a project that is not exempt.
    ///
    /// B5: that `ls-remote` is asked at most once per branch tip (`pinTipsAsked`), so a branch the pin does not have (and so
    /// gets no record) is not asked again at every turn while pushes fail or are held back.
    public func hasUnpushedWork(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> Bool {
        let tracked = try await git.checked(
            ["status", "--porcelain", "--untracked-files=no"], in: worktree.path)
        if !tracked.isEmpty { return true }
        // An untracked file autoship would keep out (`ShipExclusion`) is not work to push.
        let untracked = try await untrackedPaths(in: worktree.path)
        if !untracked.isEmpty {
            // The landing's decision with the fork point as the trunk (the push gate has none): a file a `.gitignore`
            // re-includes, or the history before the fork point tracked, is work to push, as it is work to ship.
            let keptOut = await ShipExclusion.landingKeptOut(
                untracked, in: worktree.path, target: (try? Self.operand(worktree.baseSHA)) ?? "", git: git, env: [:])
            if keptOut.count < untracked.count { return true }
        }

        let head = try await git.checked(["rev-parse", "HEAD"], in: worktree.path)
        if let pin {
            let branch = try Self.operand(worktree.branch)
            let ref = HostGitOriginPinArguments.pushedRef(branch: branch)
            let found = try await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], in: worktree.path)
            let recorded = found.ok ? found.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            if !recorded.isEmpty { return recorded != head }
            // Nothing committed since the fork point: nothing to push, and nothing to ask.
            if head == worktree.baseSHA { return false }
            // No record of the app's own: ask the pin, once per branch tip (B5); what it says is recorded when that commit is
            // in this checkout. A tip that was asked about already is not asked again: it counts as unpushed.
            guard pinTipsAsked.insert("\(worktree.path) \(branch) \(head)").inserted else { return true }
            let (env, cleanup) = GitHubCredentialProvisioner.provisionHost()
            defer { cleanup() }
            guard let published = try await remoteSHA(of: branch, pin: pin, in: worktree, env: env) else {
                return head != worktree.baseSHA
            }
            let here = try await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(published)^{commit}"], in: worktree.path)
            if here.ok { await recordPushedRef(branch: branch, commit: published, in: worktree) }
            return published != head
        }
        // Round 6f (review RC, RC-2 (a)): only an upstream whose branch IS the chat's own counts as where this work was
        // published (`push` writes that branch and no other); an upstream naming another branch (the repository's config,
        // which the agent writes) says nothing about it, and the comparison is with `baseSHA`, as for no upstream.
        if let upstream = try await configuredUpstream(of: worktree, env: [:]),
           HostPathBytes.same(upstream.branch, worktree.branch)
        {
            guard let remoteSHA = try await remoteSHA(
                of: upstream.branch, remote: upstream.remote, in: worktree, env: [:])
            else { return true }  // upstream configured but not fetched/present ⇒ assume unpushed
            return remoteSHA != head
        }
        return head != worktree.baseSHA
    }

    /// The branch's configured upstream, split into remote and remote branch name — `nil` when the
    /// branch has never been pushed (or tracks a non-remote ref, which `push -u` will re-point).
    ///
    /// Both values come from the repository's own config, which the agent writes (review 1, MF2): a remote whose name
    /// `GitRemoteManager.validateName` refuses (one that starts with `-` would reach `ls-remote` and `push` as an option), or a
    /// merge branch after `refs/heads/` that the same check refuses, is no upstream at all, so `push` falls back to
    /// `origin` and `-u` re-points it.
    private func configuredUpstream(
        of worktree: Worktree, env: [String: String]
    ) async throws -> (remote: String, branch: String)? {
        let remote = (try? await git.checked(
            ["config", "--get", "branch.\(worktree.branch).remote"], in: worktree.path, env: env)) ?? ""
        let merge = (try? await git.checked(
            ["config", "--get", "branch.\(worktree.branch).merge"], in: worktree.path, env: env)) ?? ""
        guard !remote.isEmpty, merge.hasPrefix("refs/heads/") else { return nil }
        let branch = String(merge.dropFirst("refs/heads/".count))
        guard GitRemoteManager.validateName(remote) == nil, GitRemoteManager.validateName(branch) == nil else { return nil }
        return (remote, branch)
    }

    /// Review 1, SF3 (and MF2's call-site half): a remote name, branch name, ref or commit id that came from the
    /// repository, a session record or an agent, checked before it reaches git as an operand. One that is empty or starts
    /// with `-` is refused here, before any spawn: git would read it as an option wherever no end-of-options marker stands
    /// before it, and `checkout` and `reset` accept `--end-of-options` only from git 2.44.0 (before that they keep it as
    /// their first operand). Every call that accepts the marker on git 2.24.0 and later (`rev-parse` 2.30.0) also puts
    /// `--end-of-options` before its first such operand.
    private static func operand(_ value: String) throws -> String {
        // The first BYTE (review 10 S5-5): `-\u{301}x` starts with `-` for git, though not as a Swift `Character`.
        guard !value.isEmpty, !HostPathBytes.startsWithDash(value) else {
            throw GitError.commandFailed(
                command: "git", status: 128,
                stderr: "Nucleic didn't pass \u{201C}\(value)\u{201D} to git: a name that starts with \u{201C}-\u{201D} would be read as an option.")
        }
        return value
    }

    /// Review 1, MF6: a `merge` that is not a fast-forward runs `git stash create` first, which starts `git status`
    /// inside every populated submodule the index has an entry for. Like `stashDirt`'s stash it runs on the app's checked
    /// copy of the index (host-git plan, section 3.14), passed as `GIT_INDEX_FILE`: the runner's merge gate reads the
    /// very file git then reads, which only the app writes, and refuses a copy that holds a submodule entry without
    /// `skip-worktree` (and any merge without the copy); the body marks every gitlink of the copy that way for the merge
    /// (`withGitlinksShielded`), so a repository with submodules merges. The wrapper holds `<GIT_DIR>/index.lock` for the merge's duration and writes the copy
    /// back afterwards, a conflicted merge's unmerged entries included; git leaves `MERGE_HEAD`, `MERGE_MSG` or
    /// `SQUASH_MSG` and the conflict markers where it always does. git's result is returned as it came, a conflict's
    /// non-zero status included; a refusal (the gate's, or the wrapper's) throws. `cwd` is the work tree's top, as the
    /// wrapper's work-tree guard requires.
    ///
    /// Round 6g (review RD, RD6f-4; H3-D143): with `check`, HEAD is read again INSIDE the wrapper, after
    /// `<GIT_DIR>/index.lock` is held and right before the merge (``HostGitPlumbingCommit/requireExpectedHead(git:workTree:expecting:occasion:location:)``
    /// at `cwd`: an inert `symbolic-ref`, no profile and no repository lock, so nothing re-enters the wrapper's lock). The
    /// lock is the one moment an agent can watch for; a check made before the wrapper left the whole set-up as a window.
    /// A refusal throws ``HostGitUnexpectedHead`` before git runs (the copy is written back unchanged). The caller still
    /// checks the outcome after the call (`requireExpectedOutcome`).
    private func mergeOnCheckedIndex(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        check: (site: String, expecting: HostGitPlumbingCommit.ExpectedHead, occasion: HostGitCommitOccasion)? = nil
    ) async throws -> GitCommandResult {
        try await mergeOnCheckedIndex(args, in: cwd, env: env, writingTree: false, check: check).result
    }

    /// ``mergeOnCheckedIndex(_:in:env:check:)``, and, when `writingTree` and the merge succeeded, `write-tree` of the SAME
    /// checked copy inside the wrapper (round 6e, review B2): the tree of exactly what the merge staged, from an index
    /// only the app writes (the cache-tree of the real index, which an agent can forge, is not in the copy). Nil when
    /// not asked, when the merge failed, or when `write-tree` failed (unmerged entries).
    private func mergeOnCheckedIndex(
        _ args: [String], in cwd: String, env: [String: String] = [:], writingTree: Bool,
        check: (site: String, expecting: HostGitPlumbingCommit.ExpectedHead, occasion: HostGitCommitOccasion)? = nil
    ) async throws -> (result: GitCommandResult, tree: String?) {
        let runner = self.git
        // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
        let trust = HostGitTrust.current
        return try await HostGitStaging.withCheckedIndex(
            workTree: cwd, trust: trust, dataRoot: NucleicPaths.dataRoot,
            probe: await runner.inertProbe(trust: trust)
        ) { (indexPath, _) -> (result: GitCommandResult, tree: String?) in
            if let check {
                // Round 6g (RD6f-4): the pre-check under the held index lock; the two seams around it are tests only.
                HostGitPlumbingCommit.porcelainSiteReached(check.site, workTree: cwd)
                try await HostGitPlumbingCommit.requireExpectedHead(
                    git: runner, workTree: cwd, expecting: check.expecting, occasion: check.occasion)
                HostGitPlumbingCommit.porcelainCheckPassed(check.site, workTree: cwd)
            }
            let copy = ["GIT_INDEX_FILE": indexPath]
            // Every gitlink of the copy carries `skip-worktree` for the merge and the `write-tree` (and not after), so the
            // `stash create` the merge starts cannot enter a populated submodule under its own settings; the runner's
            // merge gate admits the merge only then (`HostGitGitlinkShield`).
            return try await runner.withGitlinksShielded(in: cwd, indexPath: indexPath) {
                () async throws -> (result: GitCommandResult, tree: String?) in
                let result = try await runner.run(args, in: cwd, env: env.merging(copy) { _, own in own })
                guard writingTree, result.ok else { return (result, nil) }
                let written = try await runner.run(["write-tree"], in: cwd, env: copy)
                let tree = written.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return (result, written.ok && !tree.isEmpty ? tree : nil)
            }
        }
    }

    /// The remote's current tip for `branch`, read straight from the remote (`ls-remote`) so the
    /// answer doesn't depend on how stale our remote-tracking refs are. `nil` when the remote has
    /// no such branch, or when it can't be reached — both mean "don't claim it's up to date".
    /// H3 landing 1b (the origin pin): the same question asked of the pinned address (`HostGitOriginPinArguments.lsRemoteHead`).
    private func remoteSHA(
        of branch: String, pin: HostGitOriginPin, in worktree: Worktree, env: [String: String]
    ) async throws -> String? {
        let result = try await git.run(
            HostGitOriginPinArguments.lsRemoteHead(pin, branch: try Self.operand(branch)),
            in: worktree.path, env: env, timeout: 600)
        guard result.ok else { return nil }
        guard let line = result.stdout.split(separator: "\n").first else { return nil }
        let sha = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init)
        return sha?.isEmpty == false ? sha : nil
    }

    /// H3 landing 1b (F8): the app's own record `refs/nucleic/pin-pushed/<branch>` set to `commit` after a push, a confirmed
    /// "already published" or an answer of the pin's `ls-remote`; best-effort (the next push repeats it), never a reason
    /// to fail the push. An agent can still write any ref: this keeps the record apart from the repository's own `origin`,
    /// it is not protection against tampering (the ship-time `ls-remote` of the pin stays the truth).
    private func recordPushedRef(branch: String, commit: String, in worktree: Worktree) async {
        _ = try? await git.run(HostGitOriginPinArguments.updatePushedRef(branch: branch, commit: commit), in: worktree.path)
    }

    private func remoteSHA(
        of branch: String, remote: String, in worktree: Worktree, env: [String: String]
    ) async throws -> String? {
        let result = try await git.run(
            ["ls-remote", "--heads", "--end-of-options", try Self.operand(remote), "refs/heads/\(branch)"],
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
        let parent = try Self.operand(parentRef.value)
        // Round 6i (Z6h-5; H3-D182): the parent is read ONCE, as an id, and every use below (the ancestry question, the
        // detection diff, the re-ground diff, the blobs, the merge) names that id, never `parent` again: a short name
        // would resolve a tag of that name first and could move between two reads. A short name is the local branch
        // `refs/heads/<name>` (`parentRef` is always a local branch, see above); a value that already starts with
        // `refs/` is used as given. A ref that does not resolve (an orphaned cascade child) fails open as before.
        let parentSpec = parent.utf8.starts(with: "refs/".utf8) ? parent : "refs/heads/" + parent
        let parentRead = try await git.run(
            ["rev-parse", "--verify", "--end-of-options", "\(parentSpec)^{commit}"], in: worktree.path,
            outputLimit: 4096)
        let parentCommit = parentRead.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard parentRead.ok, !parentCommit.isEmpty else { return .clean }
        let ancestor = try await git.run(
            ["merge-base", "--is-ancestor", "--end-of-options", parentCommit, "HEAD"], in: worktree.path)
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
            // Round 6d (delta review 8 F8): `-z`, cut at NUL bytes; a listing that is not UTF-8 detects nothing (as a
            // failed diff did), and the files are then re-read on the next grant.
            // Round 6e (review B4): read as bytes; a name that is not UTF-8 is left out, the others are detected.
            let names = try await GitNameList.runRawSpliced(
                git: git,
                ["-c", "core.quotePath=false", "diff", "--name-only", "-z", "--end-of-options", preHEAD, parentCommit, "--"],
                requested.sorted(), in: worktree.path)
            if names.ok {
                let listing = GitNameList.listing(names.stdout)
                GitNameList.noteSetAside(listing, command: "diff --name-only")
                changedFiles = listing.names
                    .map { ConflictDetector.normalize($0) }
                    .filter { requested.contains($0) }
                    .sorted()
            }
        }

        // Best-effort worktree refresh.
        // Round 6f (review RB, RB-2; H3-D131): HEAD is read again right before the porcelain merge, which follows it: it
        // must still name the chat's own branch, as the app's record gives it. A throw is like the git failures above (both
        // callers use `try?` and carry on without the refresh); the merge is never run on another branch.
        // Round 6g (review RD, RD6f-4; H3-D143): that check runs INSIDE the checked-index wrapper, after its lock
        // (`check:`); and after a merge git reported done, the chat's branch must hold the parent's commit (read here,
        // before the merge) with the chat's HEAD still naming it, or the after-call refusal (M17c) is thrown, as the
        // pre-check's is (both callers use `try?`). Nothing is undone.
        // Round 6h (review Z, Z6g-10; H3-D161): the merge names `parentCommit`, the id read here, never the parent's name,
        // which git would resolve again while it runs. The message is git's own default wording for that name, given with
        // `-m` (without git's " into <branch>" suffix): `parent` is a short local branch name by this function's invariant
        // (a fork base, cascade parent or ship target: `SessionController.parentTarget` / `shipTarget`), so
        // `Merge branch '<parent>'`; a fully spelled `refs/remotes/<r>/<b>` gets git's remote-tracking form and a fully
        // spelled `refs/heads/<b>` the short name. A short `<remote>/<branch>` is not told apart from a local branch of
        // that name (no caller passes one).
        // Round 6i (Z6h-5): `parentCommit` is the id read at the top of this function (before the ancestry question).
        let mergeMessage: String
        if parent.utf8.starts(with: "refs/remotes/".utf8) {
            mergeMessage = "Merge remote-tracking branch '"
                + String(decoding: Array(parent.utf8.dropFirst("refs/remotes/".utf8.count)), as: UTF8.self) + "'"
        } else if parent.utf8.starts(with: "refs/heads/".utf8) {
            mergeMessage = "Merge branch '"
                + String(decoding: Array(parent.utf8.dropFirst("refs/heads/".utf8.count)), as: UTF8.self) + "'"
        } else {
            mergeMessage = "Merge branch '\(parent)'"
        }
        // Round 6h (6h-wiring-B, item 2): a merge call that THROWS after git started (a time-out, a cancellation, the
        // runner's output limit, a refusal after the call) may leave the merge stopped on a conflict, and nothing here is
        // journaled for recovery. Such a throw gets the clean-up of the conflict path below (`endAppMerge`: `reset
        // --merge` only while `MERGE_HEAD` is there), then the ORIGINAL error is rethrown (a failed clean-up is logged,
        // never thrown in its place). The runner's errors do not say whether git had started, so what decides is git's own
        // state, looked at by descriptor (`operationMarkers`, no git call): `MERGE_HEAD` absent right before the call and
        // present now. The pre-check's refusal (`HostGitUnexpectedHead`, thrown inside the wrapper before git runs) never
        // cleans up, nor does a look that could not be made: an agent's own merge already in progress is left alone.
        let mergeHeadBefore = HostGitPlumbingCommit.operationMarkers(workTree: worktree.path)?.markers.mergeHead
        let merge: GitCommandResult
        do {
            merge = try await mergeOnCheckedIndex(
                ["merge", "--no-edit", "-m", mergeMessage, "--end-of-options", try Self.operand(parentCommit)],
                in: worktree.path,
                check: (site: "updateFromParent",
                        expecting: HostGitPlumbingCommit.ExpectedHead.branch(worktree.branch),
                        occasion: HostGitCommitOccasion.turnEnd))
        } catch let refusal as HostGitUnexpectedHead {
            throw refusal
        } catch {
            if mergeHeadBefore == false,
               HostGitPlumbingCommit.operationMarkers(workTree: worktree.path)?.markers.mergeHead == true
            {
                do {
                    if let ended = try await HostGitPlumbingCommit.endAppMerge(git: git, in: worktree.path), !ended.ok {
                        gitWorktreeLog.notice("parent update: the stopped merge was not ended status=\(Int(ended.status), privacy: .public)")
                    }
                } catch let cleanup {
                    gitWorktreeLog.notice("parent update: the stopped merge was not ended why=\(String(describing: cleanup), privacy: .public)")
                }
            }
            throw error
        }
        if merge.ok {
            _ = try await HostGitPlumbingCommit.requireExpectedOutcome(
                git: git, workTree: worktree.path, expecting: .branch(worktree.branch), occasion: .turnEnd,
                rule: .contains(parentCommit, notEqual: nil))
        }
        if !merge.ok {
            let conflicts = try await conflictedPaths(in: worktree.path)
            // Round 6i (Z6h-3; H3-D183): the merge is ended only when it is this call's own, as on the throw path above:
            // the look before the call found no `MERGE_HEAD`. A merge the agent had in progress (the look found one, or
            // could not look) makes git refuse ("you have not concluded your merge") and its unmerged paths show as
            // conflicts here; `reset --merge` would lose the agent's resolution (MF-Z1), so that case falls through as the
            // dirty-tree refusal does.
            if mergeHeadBefore == false, !conflicts.isEmpty {
                // Round 6e (review B5): the merge this call started is ended with `reset --merge` (an autostash is stored,
                // never applied; the agent's unstaged changes the merge did not touch stay, as with `merge --abort`);
                // the conflicts are reported as before (the session pauses holding its lock).
                _ = try? await HostGitPlumbingCommit.endAppMerge(git: git, in: worktree.path)
                return ParentUpdate(
                    conflicts: conflicts.map(ConflictedPath.init), changedFiles: [], diff: "")
            }
            // Non-conflict refusal (dirty tree): fall through with the detection results.
        }

        guard !changedFiles.isEmpty else { return .clean }
        var diff = ""
        if changedFiles.count <= Self.maxRegroundDiffFiles {
            // Names read from git go back as literal pathspecs (a file named `*` is that file).
            let patch = try await git.run(
                ["-c", "core.quotePath=false", "diff", "--end-of-options", preHEAD, parentCommit, "--"] + changedFiles,
                in: worktree.path, env: GitNameList.literal)
            if patch.ok, patch.stdout.utf8.count <= Self.maxRegroundDiffBytes { diff = patch.stdout }
        }
        // Identify *what content* moved, not just that it moved: the caller's re-ground memory
        // (SessionController) keys on these shas so a re-issued edit against already-seen parent
        // content isn't re-grounded again after a lock release/re-acquire.
        var changedBlobs: [String: String] = [:]
        for f in changedFiles {
            let blob = try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(parentCommit):\(f)"], in: worktree.path,
                outputLimit: 4096)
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
        // The revisions follow the file and `--end-of-options` (git's revision parser, 2.24.0 and later).
        let branch = try Self.operand(worktree.branch)
        var args = ["bundle", "create", url.path, "--end-of-options", branch]
        let usablePrereqs = try await presentSHAs(haveSHAs, in: root)
        for sha in usablePrereqs { args.append("^\(sha)") }
        let result = try await git.run(args, in: root)
        if !result.ok {
            // A rejected prerequisite (e.g. the destination's have isn't an ancestor of the
            // branch) → fall back to a prerequisite-free full-history bundle.
            let full = try await git.run(["bundle", "create", url.path, "--end-of-options", branch], in: root)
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
        // The branch name came with the transfer: a name git's ref rules (or the refspec's own `:`, `+`, `*`) would
        // read as more than one name is refused before it reaches the refspec.
        if let why = GitRemoteManager.validateName(branch) {
            throw GitError.commandFailed(command: "git fetch <bundle>", status: 128, stderr: why)
        }
        let fetch = try await git.run(
            ["fetch", "--end-of-options", bundle.path, "refs/heads/\(branch):refs/heads/\(branch)"], in: root)
        guard fetch.ok else {
            throw GitError.commandFailed(
                command: "git fetch <bundle>", status: fetch.status, stderr: fetch.stderr)
        }
        // 3. Check the branch out into the destination worktree. Its folder is reached without a link below an
        //    agent-writable root (delta review 9 F1, round 6d), and its missing folders are made without following one.
        //    Round 6e: the folder is made inside the HELD base and git runs in it by descriptor
        //    (`WorktreeFolders.addWorktree`, which also opens the base and makes its missing folders through descriptors).
        let add = try await WorktreeFolders.addWorktree(
            git: git, root: root, path: destPath, options: [], commitish: [branch])
        guard add.ok else {
            _ = try? await git.run(["branch", "-D", "--end-of-options", branch], in: root)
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
            let check = try await git.run(["cat-file", "-e", "--end-of-options", "\(sha)^{commit}"], in: root)
            if check.ok { present.append(sha) }
        }
        return present
    }

    public func branchExists(_ name: String, in project: Project) async throws -> Bool {
        let result = try await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(name)"], in: project.rootPath)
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
    ///
    /// H3: git runs only in a folder that is a work tree of its own (`cleanMayRun`): a chat folder with no `.git`
    /// entry is left alone, whatever repository lies above it (the project's, which excludes `.nucleic/`, would
    /// call everything in the folder "ignored" and delete it). Skipped, this returns normally: nothing was cleaned.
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
        let arguments = ["clean", "-ffdX", "--"] + pathspecs
        guard Self.cleanMayRun(in: worktree.path, arguments: arguments) else { return }
        try await git.checked(arguments, in: worktree.path)
    }

    /// The two guards of `cleanBuildArtifacts`, both required, checked without running git:
    /// (i) `lstat(<folder>/.git)` finds an entry (of any kind: what a link or a pointer file does with it is the
    /// hardened call's business, as before); (ii) the work tree the hardened resolver finds for THIS call (the very
    /// argument list, `HostGitLocationResolver.resolve` with the current trust and no caller environment) is exactly
    /// the folder, byte for byte, in the resolver's canonical form: `checkWorkTree(<folder>)` gives that form (lexical
    /// path, the file system's spelling, links followed only above every agent-writable root, so a temporary folder
    /// behind `/var` -> `/private/var` is the same on both sides). A refusal by the resolver passes (ii): the
    /// hardened call refuses it as it always did and runs nothing; only a call that WOULD run git, in a work tree that
    /// is not the folder (or in none), fails it. (ii) is the second line: with a `.git` entry in the folder the
    /// resolver takes the folder itself, so (ii) differs from (i) when the kernel and the resolver read the path
    /// differently (a `..` component after a link) or when the entry changes between (i) and the resolve; app-made
    /// paths hold no `..`, so neither case is reachable today, and (ii) is a second line.
    /// A failed guard writes one log line per folder per process, constant text and no path, and nothing else.
    private static func cleanMayRun(in path: String, arguments: [String]) -> Bool {
        let hasGitEntry = HostPathBytes.withKernelPath((path as NSString).appendingPathComponent(".git")) { kernel -> Bool in
            var info = stat()
            return lstat(kernel, &info) == 0
        } ?? false
        var allowed = hasGitEntry
        if hasGitEntry {
            let trust = HostGitTrust.current
            switch HostGitLocationResolver.resolve(cwd: path, args: arguments, callerEnvironment: [:], trust: trust) {
            case .failure:
                allowed = true
            case .success(let found):
                var same = false
                if let tree = found?.workTree,
                   case .success(let own) = HostGitLocationResolver.checkWorkTree(path, trust: trust),
                   let ownTree = own.workTree
                {
                    same = tree.utf8.elementsEqual(ownTree.utf8)
                }
                allowed = same
            }
        }
        if !allowed {
            struct Logged {
                nonisolated(unsafe) static var folders: Set<String> = []
                static let lock = NSLock()
            }
            let first = Logged.lock.withLock { Logged.folders.insert(path).inserted }
            if first {
                gitWorktreeLog.notice("build-artifact clean skipped in a chat folder that is not a work tree of its own")
            }
        }
        return allowed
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
        // Delta review 9 F1 (round 6d): nothing below the worktree's folder is removed through a link below an
        // agent-writable root (its existing part is checked; nothing is created). Round 6e (review B8): with the
        // removal's own text (`.removal`), not the chat-worktree one.
        do {
            try WorktreeFolders.prepare((worktree.path as NSString).deletingLastPathComponent, creating: false)
        } catch HostGitRefusal.linkedFolder {
            throw HostGitRefusal.linkedFolder(.removal)
        }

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
            // Host-git plan 3.12.4 (H3-D90): no `worktree remove` without `--force`. Its own check starts a child
            // `git status` that reads the calling git directory's profile, and a submodule's own config in a race,
            // so the app checks the checkout itself (`GitOperationSafety.probe`) and then forces; a checkout the
            // probe does not find settled and clean fails with git's own wording. The probe ignores edits inside a
            // submodule's folder, as the owner decided (8.4 (2)).
            let notCleanWording =
                "fatal: '\(worktree.path)' contains modified or untracked files, use --force to delete it"
            if isReclaim {
                if dirPresent {
                    // Force only a checkout that is still settled, clean (so nothing but ignored files can be
                    // left) and at the committed head: the probe and forced removal that used to follow a refused
                    // plain removal are now the only removal.
                    let again = await GitOperationSafety.probe(worktree.path, git: git)
                    guard again.isSettled, again.isClean, again.headOID == headAfterWIP else {
                        throw GitReclaimError.removalRefused(
                            notCleanWording + GitOperationReconciler.describe(again))
                    }
                    // Round 6e: no `git worktree remove` (it deletes by path, through a link swapped in above the
                    // folder): the folder through descriptors of the held base, then its registration.
                    let rm = try await WorktreeFolders.removeWorktree(git: git, root: root, path: worktree.path)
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
                    // Host-git plan 3.12.4 (H3-D70): never by path. Only its name is kept; the entry
                    // of that name in `<C>/worktrees` of the location rule's common directory is
                    // checked for `locked` and removed relative to descriptors, never through a link.
                    guard case .success(.some(let location)) = HostGitLocationResolver.resolve(
                        cwd: root, args: ["worktree", "remove", "--force", worktree.path],
                        callerEnvironment: [:], trust: HostGitTrust.current)
                    else {
                        throw GitReclaimError.removalRefused(
                            "the repository's git folder did not pass the location check; "
                                + "the registration of \(path) was left in place")
                    }
                    let name = (adminDir as NSString).lastPathComponent
                    var locked = false
                    do {
                        let common = try HostGitDescriptorFiles.openDirectory(
                            location.commonDirectory, expected: nil)
                        defer { HostGitDescriptorFiles.close(common) }
                        let registry = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
                        defer { HostGitDescriptorFiles.close(registry) }
                        let admin = try HostGitDescriptorFiles.openDirectory(named: name, in: registry)
                        defer { HostGitDescriptorFiles.close(admin) }
                        _ = try HostGitDescriptorFiles.readRegularFile(
                            named: "locked", in: admin, limit: HostGitLocationResolver.pointerReadLimit)
                        locked = true
                    } catch let failure as SessionFileOpen.Failure where failure.isMissing {
                        // No `locked` (or no registration left): nothing keeps it.
                    } catch {
                        // A `locked` that is not a readable regular file, or an entry that is not a
                        // real directory: kept, as a lock would keep it.
                        locked = true
                    }
                    if !locked {
                        try HostGitWorktreeAdmin.removeAdminDirectory(
                            location: location, named: name, dataRoot: NucleicPaths.dataRoot)
                        removal = "registration pruned"
                    } else {
                        removal = "registration kept"
                    }
                }
            } else {
                // A forced discard forces as before. A plain one is the probe, then `--force` (see above):
                // a checkout whose folder is gone has nothing to check, as git's own check skips it too.
                if !force, fm.fileExists(atPath: worktree.path) {
                    let checked = await GitOperationSafety.probe(worktree.path, git: git)
                    guard checked.isSettled, checked.isClean else {
                        throw GitError.commandFailed(
                            command: "git worktree remove", status: 128, stderr: notCleanWording)
                    }
                }
                // Round 6e: as above, through descriptors (`WorktreeFolders.removeWorktree`).
                let rm = try await WorktreeFolders.removeWorktree(git: git, root: root, path: worktree.path)
                if rm.ok {
                    removal = "removed"
                } else if force {
                    // The dir may already be gone; drop only its own stale registration, by descriptor
                    // (host-git plan 3.12.4, H3-D70: no host `worktree prune`), and continue to branch delete.
                    if case .success(.some(let location)) = HostGitLocationResolver.resolve(
                        cwd: root, args: ["worktree", "remove", "--force", worktree.path],
                        callerEnvironment: [:], trust: HostGitTrust.current)
                    {
                        _ = try? HostGitWorktreeAdmin.prune(
                            location: location, path: worktree.path, dataRoot: NucleicPaths.dataRoot)
                    }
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
                        ["branch", (isReclaim || force) ? "-D" : "-d", "--end-of-options", worktree.branch], in: root)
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
        // Round 6e (review C, C-8): unreadable, rejected and newer-build entries are counted, never named. The
        // settlement reports failed claims; the listing reports entries that do not decode: different entries.
        var unreadable = 0
        for settlement in await reconciler.settleAll(in: journal) {
            switch settlement {
            case .unreadable, .newerBuild:
                unreadable += 1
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
            case .unreadable, .newerBuild:
                unreadable += 1
            case .record(let record):
                if record.kind != GitOperationRecord.reclaimKind, record.blocks(checkoutPath: checkoutPath) {
                    pending.append(record.operationID)
                }
            }
        }
        guard pending.isEmpty, unreadable == 0 else {
            throw GitOperationJournalError.pendingRecovery(
                operationIDs: Array(Set(pending)).sorted(), checkout: checkoutPath, unreadable: unreadable)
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
        // `worktree add` doesn't refuse the path: only the registration naming this path, by
        // descriptor (host-git plan 3.12.4, H3-D70; no host `worktree prune`, which follows a linked
        // `<C>/worktrees`). Best-effort as before; a location that does not pass is refused by the
        // runner at the `worktree add`.
        if case .success(.some(let location)) = HostGitLocationResolver.resolve(
            cwd: root, args: ["worktree", "add"], callerEnvironment: [:], trust: HostGitTrust.current)
        {
            _ = try? HostGitWorktreeAdmin.prune(
                location: location, path: worktree.path, dataRoot: NucleicPaths.dataRoot)
        }
        // The worktree's folder is reached without a link below an agent-writable root (delta review 9 F1, round 6d).
        // Round 6e: and made inside the HELD base, with git running in it by descriptor (`WorktreeFolders.addWorktree`).
        // Round 6e (review B8): a linked folder refuses with the restore's own text (`.restore`).
        do {
            try WorktreeFolders.prepare((worktree.path as NSString).deletingLastPathComponent)
        } catch HostGitRefusal.linkedFolder {
            throw HostGitRefusal.linkedFolder(.restore)
        }
        if try await branchExists(worktree.branch, in: project) {
            let add = try await WorktreeFolders.addWorktree(
                git: git, root: root, path: worktree.path, options: [],
                commitish: [try Self.operand(worktree.branch)])
            guard add.ok else {
                throw GitError.commandFailed(
                    command: "git worktree add \(worktree.path) \(worktree.branch)",
                    status: add.status, stderr: add.stderr)
            }
            return .restored
        }
        let add = try await WorktreeFolders.addWorktree(
            git: git, root: root, path: worktree.path, options: ["-b", try Self.operand(worktree.branch)],
            commitish: [try Self.operand(worktree.baseSHA)])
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
        // By bytes (review 10): a lane folder whose name starts with a combining mark is still below `.lanes`.
        return HostPathBytes.isStrictlyInside(canonical(path), root: lanes)
    }

    public func reconcile(_ project: Project, expected: [Worktree]) async throws -> [Orphan] {
        let root = project.rootPath
        // Round 6e (review B10): the `-z` listing, read as bytes (`GitPromotionSafety.worktrees`).
        let mainRoot = Self.canonical(root)
        let actual = Set(try await GitPromotionSafety.worktrees(in: root, git: git)
            .map { Self.canonical($0.path) }
            .filter { $0 != mainRoot })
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
        // Drop the stale registration of each listed worktree whose folder is gone, one at a time and
        // by descriptor (host-git plan 3.12.4, H3-D70): no host `worktree prune`, which follows a linked
        // `<C>/worktrees` and removes everything it finds there. Best-effort, as before.
        let missing = actual.filter { !FileManager.default.fileExists(atPath: $0) }.sorted()
        if !missing.isEmpty,
           case .success(.some(let location)) = HostGitLocationResolver.resolve(
               cwd: root, args: ["worktree", "list"], callerEnvironment: [:], trust: HostGitTrust.current)
        {
            for stale in missing {
                _ = try? HostGitWorktreeAdmin.prune(
                    location: location, path: stale, dataRoot: NucleicPaths.dataRoot)
            }
        }
        return orphans
    }

    // MARK: - git helpers

    // Round 6d (delta review 8 F8, review 10 S3-2): both lists with `-z`, cut at NUL bytes; a name that is not UTF-8
    // refuses the call (``GitNameList``), where it used to come back mangled.
    private func conflictedPaths(in cwd: String) async throws -> [String] {
        try await GitNameList.names(git: git, ["diff", "--name-only", "-z", "--diff-filter=U"], in: cwd)
    }

    private func untrackedPaths(in cwd: String) async throws -> [String] {
        try await GitNameList.names(git: git, ["ls-files", "-z", "--others", "--exclude-standard"], in: cwd)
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

    /// Paths from `git worktree list --porcelain`, excluding the main checkout. Round 6f (review RB, RB-5): no app code
    /// calls this line-form parser any more (the callers moved to the strict `-z` listing); it stays for its tests only.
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
    /// `git worktree list --porcelain`. Detached worktrees (no `branch` line) are skipped. Round 6e (review B10): the app
    /// no longer reads the line form (`integrate` and `reconcile` use `GitPromotionSafety.worktrees`, `-z`). Round 6f
    /// (review RB, RB-5): until then `ProjectRelocator.verify` and `linkedWorktrees` still read it through
    /// ``parseWorktreeList(_:excluding:)``; they now read the `-z` listing as well, so no app code calls this, that
    /// function or `GitPromotionSafety.parseWorktrees(_:)` (the line forms) any more: they stay for their tests only.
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

    /// `git diff --numstat -z` (round 6d): `<added>\t<removed>\t<path>\0` per file, or `<added>\t<removed>\t\0<old>\0<new>\0`
    /// for a rename or copy (the new path is the key). Keyed by the path's bytes; a binary file's `-` counts as 0. Throws
    /// ``GitNameList/NotUTF8`` for a name that is not UTF-8.
    static func parseNumstatZ(_ output: String) throws -> [HostPathBytes.PathKey: (added: Int, removed: Int)] {
        try parseNumstatZ(bytes: Array(output.utf8))
    }

    /// ``parseNumstatZ(_:)`` on the bytes git wrote (round 6e, review B4): a record whose path is not UTF-8 is left out
    /// (a rename's pair is skipped whole, so the records after it stay aligned); never throws for a name.
    static func parseNumstatZ(bytes output: [UInt8]) throws -> [HostPathBytes.PathKey: (added: Int, removed: Int)] {
        let pieces = HostPathBytes.splitAtNUL(output)
        var result: [HostPathBytes.PathKey: (added: Int, removed: Int)] = [:]
        var index = 0
        while index < pieces.count {
            // Cut at the first two tab BYTES: the path after them is kept whole, whatever it holds.
            let bytes = pieces[index]
            index += 1
            guard let first = bytes.firstIndex(of: 0x09),
                  let second = bytes[(first + 1)...].firstIndex(of: 0x09),
                  let addedText = HostPathBytes.validUTF8(bytes[..<first]),
                  let removedText = HostPathBytes.validUTF8(bytes[(first + 1)..<second]),
                  let path = HostPathBytes.validUTF8(bytes[(second + 1)...])
            else { continue }
            let counts = (added: Int(addedText) ?? 0, removed: Int(removedText) ?? 0)
            if path.isEmpty {
                // A rename or copy: the old and the new path follow as pieces of their own.
                guard index + 1 < pieces.count else { break }
                result[HostPathBytes.PathKey(bytes: pieces[index + 1])] = counts
                index += 2
            } else {
                result[HostPathBytes.PathKey(path)] = counts
            }
        }
        return result
    }

    /// `git diff --name-status -z` (round 6d): `<status>\0<path>\0`, or `<R|C><score>\0<old>\0<new>\0`.
    static func parseNameStatusZ(_ output: String) throws -> [NameStatusEntry] {
        try parseNameStatusZ(bytes: Array(output.utf8))
    }

    /// ``parseNameStatusZ(_:)`` on the bytes git wrote (round 6e, review B4): an entry whose path (or, for a rename, either
    /// path) is not UTF-8 is left out, the pieces after it read as before; never throws for a name.
    static func parseNameStatusZ(bytes output: [UInt8]) throws -> [NameStatusEntry] {
        let pieces = HostPathBytes.splitAtNUL(output)
        var entries: [NameStatusEntry] = []
        var index = 0
        while index < pieces.count {
            let code: Character = pieces[index].first.map { Character(Unicode.Scalar($0)) } ?? " "
            index += 1
            switch code {
            case "R", "C":
                guard index + 1 < pieces.count else { return entries }
                if let old = HostPathBytes.validUTF8(pieces[index]), let new = HostPathBytes.validUTF8(pieces[index + 1]) {
                    entries.append(.init(status: code == "R" ? .renamed : .copied, path: new, oldPath: old))
                }
                index += 2
            case "A", "M", "D", "T":
                guard index < pieces.count else { return entries }
                let status: FileDiff.Status = code == "A" ? .added : code == "D" ? .deleted : .modified
                // A type change (`T`) was dropped by the line parser; it is a modification of the path.
                if let path = HostPathBytes.validUTF8(pieces[index]) {
                    entries.append(.init(status: status, path: path, oldPath: nil))
                }
                index += 1
            default:
                // `U` (unmerged), `X` and anything unknown carry one path: skipped, as the line parser skipped them.
                index += 1
            }
        }
        return entries
    }
}

// MARK: - Names read from git (round 6d: delta review 8 F8, review 10 S3-2 and S2-10)

/// Lists of file names read from git. Every such list is asked for with `-z` and cut at NUL bytes, never at
/// `Character`s or line ends: without `-z` git quotes a name holding a tab, a line feed, a `"` or (without
/// `core.quotePath=false`) any non-ASCII byte, so such a file was never attributed, shipped or removed, and a name with a
/// line feed split in two. Names handed back to git as pathspecs go with ``literal``, so a file named `*` or `:(glob)x`
/// is that file.
///
/// Round 6e (review B4): the runner's `run` hands its output over as a `String` decoded from UTF-8 with replacement, in
/// which a name that is not UTF-8 and a valid name that really holds U+FFFD look the same; round 6d refused both, so one
/// valid name (APFS accepts U+FFFD) failed every chat's promotion with an untrue text and silently stopped residue
/// capture. The lists are now read as BYTES (``runRaw(git:_:in:env:)``, the runner's `runRedirected` into a private
/// file), and validity is decided on the bytes before any decoding: a name holding U+FFFD is an ordinary name; only an
/// entry whose bytes are really not UTF-8 is set aside (``Listing/setAside``; such a name cannot be passed back to git as
/// an argument), the others proceed. A caller for which a missing entry would be unsafe (the ship's keep-out list, the
/// journal's proofs) refuses instead (``checkedNames(git:_:in:env:)``), with a text that names the entry, escaped and
/// bounded, and says what to do.
enum GitNameList {
    /// A listing with a name that is not UTF-8, refused by a caller that cannot leave it out.
    struct NotUTF8: Error, Sendable, Equatable, CustomStringConvertible {
        let command: String
        /// The first such entry, as git wrote it (nil when not known).
        var entry: [UInt8]? = nil
        /// How many entries of the listing are not UTF-8.
        var count: Int = 1

        var description: String {
            let named = entry.map { "the name of a file in it, shown here as \(GitNameList.shownBytes($0))," }
                ?? "the name of a file in it"
            let more = count > 1 ? " (and \(count - 1) more)" : ""
            // Round 6g (H3-D142): the call is named without `git`, so no text shows an unguarded git command.
            // Round 6h (H3-D159, RA-6): the agent renames or removes the file in its sandbox.
            return "Nucleic didn't use the list of files from git (`\(command)`): \(named) is not valid UTF-8\(more), "
                + "and Nucleic can't pass such a name back to git. Ask the agent of one of this project's chats to rename "
                + "or remove that file, then try again."
        }
    }

    /// A command's result with stdout exactly as git wrote it.
    struct RawResult: Sendable {
        let status: Int32
        let stdout: [UInt8]
        let stderr: String
        var ok: Bool { status == 0 }
    }

    /// The names of a `-z` listing that are valid UTF-8, in order, and the entries that are not, as git wrote them.
    struct Listing: Sendable, Equatable {
        var names: [String] = []
        var setAside: [[UInt8]] = []
    }

    /// The environment that makes every pathspec of a call literal (git's `GIT_LITERAL_PATHSPECS`).
    static let literal = ["GIT_LITERAL_PATHSPECS": "1"]

    /// `git <args>` through the hardened runner (`runRedirected`, the same rule as `run`), its stdout as bytes: written
    /// into a file in a fresh private folder (0700) under the temporary directory, read back, removed.
    static func runRaw(
        git: GitRunner, _ args: [String], in cwd: String, env: [String: String] = [:]
    ) async throws -> RawResult {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-git-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("stdout")
        let result = try await git.runRedirected(args, in: cwd, env: env, stdoutFile: file)
        let data = (try? Data(contentsOf: file)) ?? Data()
        return RawResult(status: result.status, stdout: [UInt8](data), stderr: result.stderr)
    }

    /// ``runRaw(git:_:in:env:)`` of `leading + items`, split as `GitRunner.runSpliced` splits it (only for listings each
    /// invocation may carry a subset of): stdout concatenated in order, status and stderr from the first failing batch.
    static func runRawSpliced(
        git: GitRunner, _ leading: [String], _ items: [String], in cwd: String, env: [String: String] = [:]
    ) async throws -> RawResult {
        let runs = GitRunner.batches(items, leading: leading.count)
        var stdout: [UInt8] = []
        var failure: RawResult?
        var last: RawResult?
        for batch in (runs.isEmpty ? [[]] : runs) {
            let result = try await runRaw(git: git, leading + batch, in: cwd, env: env)
            stdout += result.stdout
            if !result.ok, failure == nil { failure = result }
            last = result
        }
        let representative = failure ?? last
        return RawResult(status: representative?.status ?? 0, stdout: stdout, stderr: representative?.stderr ?? "")
    }

    /// The NUL-separated pieces of `bytes`, decided on the bytes: valid UTF-8 (U+FFFD included) is a name, anything else
    /// is set aside. Empty pieces are dropped unless `keepingEmpty`; a final NUL ends the last piece.
    static func listing<B: Sequence>(_ bytes: B, keepingEmpty: Bool = false) -> Listing where B.Element == UInt8 {
        var listing = Listing()
        for piece in HostPathBytes.splitAtNUL(bytes) {
            if piece.isEmpty && !keepingEmpty { continue }
            if let name = HostPathBytes.validUTF8(piece) {
                listing.names.append(name)
            } else {
                listing.setAside.append(piece)
            }
        }
        return listing
    }

    /// The names of `bytes`, or ``NotUTF8`` naming the first entry that is not UTF-8.
    static func split(bytes: [UInt8], command: String, keepingEmpty: Bool = false) throws -> [String] {
        let listing = listing(bytes, keepingEmpty: keepingEmpty)
        if let first = listing.setAside.first {
            throw NotUTF8(command: command, entry: first, count: listing.setAside.count)
        }
        return listing.names
    }

    /// The NUL-separated pieces of an already decoded `output` as strings (tests, and outputs that never hold a name
    /// that is not UTF-8). Round 6e (review B4): a name holding U+FFFD is a name like any other; this form cannot see
    /// whether the bytes were UTF-8, so every caller that lists FILE NAMES reads bytes (``runRaw(git:_:in:env:)``).
    static func split(_ output: String, command: String, keepingEmpty: Bool = false) throws -> [String] {
        try split(bytes: Array(output.utf8), command: command, keepingEmpty: keepingEmpty)
    }

    /// `git <args>` with `-c core.quotePath=false` in front, its raw stdout bytes (never trimmed: a name may begin or end
    /// with a blank), or `GitError.commandFailed` for a non-zero exit. `args` must ask for `-z` output.
    static func output(
        git: GitRunner, _ args: [String], in cwd: String, env: [String: String] = [:]
    ) async throws -> [UInt8] {
        let arguments = ["-c", "core.quotePath=false"] + args
        let result = try await runRaw(git: git, arguments, in: cwd, env: env)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git " + arguments.joined(separator: " "), status: result.status, stderr: result.stderr)
        }
        return result.stdout
    }

    /// ``output(git:_:in:env:)`` cut into names (empty pieces dropped); an entry that is not UTF-8 is left out and
    /// counted in one log line (no name logged). For lists that display, count or hold locks.
    static func names(
        git: GitRunner, _ args: [String], in cwd: String, env: [String: String] = [:]
    ) async throws -> [String] {
        let listing = listing(try await output(git: git, args, in: cwd, env: env))
        noteSetAside(listing, command: args.prefix(2).joined(separator: " "))
        return listing.names
    }

    /// ``output(git:_:in:env:)`` cut into names, or ``NotUTF8`` when an entry is not UTF-8: for a caller that must not
    /// go on without it (what the ship keeps out, what the journal proves).
    static func checkedNames(
        git: GitRunner, _ args: [String], in cwd: String, env: [String: String] = [:]
    ) async throws -> [String] {
        try split(bytes: try await output(git: git, args, in: cwd, env: env), command: args.prefix(2).joined(separator: " "))
    }

    /// One log line when `listing` set entries aside: the command's first words and the count, never a name.
    static func noteSetAside(_ listing: Listing, command: String) {
        guard !listing.setAside.isEmpty else { return }
        gitWorktreeLog.notice("names not UTF-8 left out count=\(listing.setAside.count, privacy: .public) command=\(command, privacy: .public)")
    }

    /// An entry as a text shows it: in curly quotation marks, printable ASCII as itself (a backslash, a backtick and the
    /// quotation marks escaped), every other byte as `\xHH`, at most 80 bytes (then `…`).
    static func shownBytes(_ bytes: [UInt8]) -> String {
        var out = ""
        for byte in bytes.prefix(80) {
            switch byte {
            case 0x20...0x7E where byte != 0x5C && byte != 0x60 && byte != 0x22:
                out.append(Character(Unicode.Scalar(byte)))
            default:
                let hex = String(byte, radix: 16, uppercase: true)
                out += "\\x" + (byte < 0x10 ? "0" : "") + hex
            }
        }
        return "\u{201C}" + out + (bytes.count > 80 ? "\u{2026}" : "") + "\u{201D}"
    }
}

// MARK: - Folders below the worktree base (round 6d: delta review 9 F1)

/// Where the app creates, moves or removes a worktree, its folder must be reached from the project without passing a
/// link below an agent-writable root: an agent that replaces `<project>/.nucleic/worktrees` (or a folder on the way) by
/// a link to another folder of the user's would otherwise have the chat's worktree created there, and the chat's
/// container would get that folder read-write. The resolver's own walk decides
/// (`HostGitLocationResolver.linkFreePath`): links ABOVE every root are followed as before (a base the user configured
/// outside the project is the user's own path), a link or a non-folder below a root refuses with M29
/// (`HostGitRefusal.linkedFolder(.worktree)`). Outside every root nothing changes.
///
/// Round 6e (reviews of round 6d: B7, C-5): the check and the use are one. The base is opened by that walk and HELD
/// (`open`). Missing folders are made with `mkdirat` through the walk's descriptors. A new worktree's folder is made
/// inside the held base by the app (`mkdirat`), and git is started in it by descriptor and told `.`
/// (`GitRunner.run(_:inHeld:workTree:…)`). Removal goes through descriptors and the descriptor-based worktree
/// administration, never through `git worktree remove`, which deletes by path (measured: it deleted a victim folder
/// behind a swapped-in link). After the walk, nothing below the base is created, listed or removed by path.
enum WorktreeFolders {
    /// Checks the deepest existing ancestor of `folder` (the walk refuses a missing component below a root, so the part
    /// that does not exist yet is not asked about), then, when `creating`, makes the missing folders one at a time with
    /// `mkdir` (which never follows a link at the name it creates) and checks the whole path again.
    ///
    /// Round 6e: kept, source-compatible, for the callers not yet moved to `open` (`NvrsionTrunk.ensureTrunk`,
    /// `GitPromotion.begin`). It is stricter now: the folders are made with `mkdirat` through descriptors, and the whole
    /// path is opened by a walk that follows no link at all (`open`); the descriptor is then let go. Without `creating`,
    /// a folder that does not exist yet passes as before, when its existing part passes.
    static func prepare(_ folder: String, creating: Bool = true) throws {
        #if os(Windows)
        let refusal = HostGitRefusal.linkedFolder(.worktree)
        guard let lexical = HostPathBytes.lexical(folder), lexical.utf8.first == HostPathBytes.slash else {
            throw refusal
        }
        let trust = HostGitTrust.current
        var existing = lexical
        var missing: [String] = []
        while !entryExists(existing) {
            guard let parent = HostPathBytes.parent(existing) else { throw refusal }
            missing.append(HostPathBytes.lastComponent(existing))
            existing = parent
        }
        guard HostGitLocationResolver.linkFreePath(existing, trust: trust) != nil else { throw refusal }
        guard creating, !missing.isEmpty else { return }
        var current = existing
        for name in missing.reversed() {
            current = current == "/" ? "/" + name : current + "/" + name
            try FileManager.default.createDirectory(atPath: current, withIntermediateDirectories: false)
        }
        guard HostGitLocationResolver.linkFreePath(lexical, trust: trust) != nil else { throw refusal }
        #else
        do {
            _ = try open(folder, creating: creating)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT && !creating {
            // The folder does not exist yet; its existing part passed `open`'s walk.
        }
        #endif
    }

    #if !os(Windows)
    /// Round 6e: the folder `folder` (a worktree base, or the folder of one worktree's parent), opened and HELD.
    /// 1. Its deepest existing ancestor must pass `HostGitLocationResolver.linkFreePath`, as before. That means no link
    ///    below an agent-writable root, and the links above it (the user's own: a base configured outside the project,
    ///    `/tmp` → `/private/tmp`) are replaced by their targets.
    /// 2. Then the walked path plus the missing part is opened from `/` by `HostGitHeldDirectory.open(walking:)`, which
    ///    follows no link at any component. When `creating`, the missing folders are made (0755) with `mkdirat`
    ///    relative to the walk's own descriptors.
    /// The returned object holds the descriptor (see `HostGitHeldDirectory` for ownership); its `path` is the walked
    /// spelling.
    /// Throws:
    /// - M29 (`HostGitRefusal.linkedFolder(.worktree)`) for a link or a non-folder anywhere, or a path that cannot be
    ///   read by bytes;
    /// - `SessionFileOpen.Failure(ENOENT)` for a missing folder when not `creating`;
    /// - `GitError.commandFailed("mkdir", …)` for a folder that cannot be made, as before.
    static func open(_ folder: String, creating: Bool = true) throws -> HostGitHeldDirectory {
        let refusal = HostGitRefusal.linkedFolder(.worktree)
        guard let lexical = HostPathBytes.lexical(folder), lexical.utf8.first == HostPathBytes.slash else {
            throw refusal
        }
        let trust = HostGitTrust.current
        var existing = lexical
        var missing: [String] = []
        while !entryExists(existing) {
            guard let parent = HostPathBytes.parent(existing) else { throw refusal }
            missing.append(HostPathBytes.lastComponent(existing))
            existing = parent
        }
        guard let walked = HostGitLocationResolver.linkFreePath(existing, trust: trust),
              let full = HostPathBytes.lexical(([walked] + missing.reversed()).joined(separator: "/"))
        else { throw refusal }
        do {
            return try HostGitHeldDirectory.open(walking: full, creatingMode: creating ? 0o755 : nil)
        } catch let failure as SessionFileOpen.Failure {
            switch failure.code {
            case ENOENT where !creating:
                throw failure
            case ELOOP, ENOTDIR, EINVAL, ESTALE:
                throw refusal
            default:
                throw GitError.commandFailed(
                    command: "mkdir", status: failure.code, stderr: "could not create the worktree folder")
            }
        }
    }

    #if DEBUG
    /// Round 6e: test seams, compiled out of release builds. `afterFolderCheck` runs with the worktree's path once
    /// `addWorktree` has made and holds the new folder (before git runs), and once `removeWorktree` holds the folder it
    /// will remove (before anything is removed). It only gives a test the moment to swap a folder for a link.
    enum TestHooks {
        @TaskLocal static var afterFolderCheck: (@Sendable (_ path: String) -> Void)? = nil
    }
    #endif
    #endif

    /// Round 6e: `git worktree add <options> <path> <commit-ish>`, with nothing below the base reached by path.
    /// 1. The base (`path`'s parent) is opened and held (`open`; its missing folders made through descriptors).
    /// 2. The worktree's folder is made by the app inside it (`mkdirat`; an existing entry, a planted link included,
    ///    answers git's own "already exists").
    /// 3. In that folder, by descriptor, `git --git-dir=<the project's git directory> worktree add --no-checkout
    ///    <options> --end-of-options . <commit-ish>` runs with no work tree (`HostGitHeldWorkTree.noWorkTree`). The git
    ///    directory is the location rule's for `root`; it stays absolute, the accepted part.
    /// 4. Through the base's descriptor, `<name>` is checked to still be that folder (a real directory, the same device
    ///    and inode) and its `.git` to be a regular file.
    /// 5. The checkout runs by descriptor in the same folder: `git reset --hard --no-recurse-submodules`, exactly what
    ///    `worktree add` runs itself, as an ordinary hardened call with `GIT_WORK_TREE=.` (`.heldFolder`). Round 6f
    ///    (review RA, S2-2 and S5-1): git starts in that folder by descriptor, but it resolves `.` to a path once at
    ///    start-up and then works by that path, so the folder is reached by path in the window from git's start to the
    ///    checkout (about a millisecond, an interval an agent cannot trigger: it happens only while the app makes the
    ///    worktree). That window is an accepted limit of the first landing (H3-D125).
    /// On any failure after step 2, the half-made worktree is undone through descriptors: its registration (the entry of
    /// `<C>/worktrees` whose back-link names this very folder, `HostGitWorktreeAdmin.registration`), then the folder
    /// (only while `<name>` is still it). A branch the call made is the caller's to delete, as before. The answer is git's
    /// result (status 128 and git's wording for the app's own refusals); a refusal of the runner is thrown, as before.
    /// Windows: the call by path, as before.
    static func addWorktree(
        git: GitRunner, root: String, path: String, options: [String], commitish: [String]
    ) async throws -> GitCommandResult {
        #if os(Windows)
        return try await git.run(["worktree", "add"] + options + ["--end-of-options", path] + commitish, in: root)
        #else
        let name = HostPathBytes.lastComponent(path)
        guard HostPathBytes.isComponent(name), let parent = HostPathBytes.parent(path) else {
            throw HostGitRefusal.linkedFolder(.worktree)
        }
        let location = try projectLocation(root: root, args: ["worktree", "add"])
        let base = try open(parent, creating: true)
        let folder: HostGitHeldDirectory
        do {
            folder = try base.makeChild(named: name)
        } catch let failure as SessionFileOpen.Failure where failure.code == EEXIST {
            return GitCommandResult(status: 128, stdout: "", stderr: "fatal: '\(path)' already exists\n")
        } catch {
            throw HostGitRefusal.linkedFolder(.worktree)
        }
        #if DEBUG
        TestHooks.afterFolderCheck?(path)
        #endif
        func undo() {
            if let registration = try? HostGitWorktreeAdmin.registration(location: location, worktree: folder.descriptor) {
                try? HostGitWorktreeAdmin.removeAdminDirectory(
                    location: location, named: registration.name, dataRoot: NucleicPaths.dataRoot)
            }
            _ = try? HostGitDescriptorFiles.removeTree(named: name, in: base.descriptor, expected: folder.identity)
        }
        do {
            let add = try await git.run(
                ["--git-dir=" + location.gitDirectory, "worktree", "add", "--no-checkout"] + options
                    + ["--end-of-options", "."] + commitish,
                inHeld: folder, workTree: .noWorkTree)
            guard add.ok else {
                undo()
                return add
            }
            guard base.childFolderIdentity(name) == folder.identity,
                  (try? HostGitDescriptorFiles.readRegularFile(
                      named: ".git", in: folder.descriptor, limit: HostGitLocationResolver.pointerReadLimit)) != nil
            else {
                undo()
                return GitCommandResult(
                    status: 128, stdout: "", stderr: "fatal: '\(path)' was replaced while the worktree was made\n")
            }
            let checkout = try await git.run(
                ["reset", "--hard", "--no-recurse-submodules"], inHeld: folder, workTree: .heldFolder)
            guard checkout.ok else {
                undo()
                return checkout
            }
            return add
        } catch {
            undo()
            throw error
        }
        #endif
    }

    /// Round 6e: what `git worktree remove --force <path>` did, without `git worktree remove`. git deletes the folder
    /// BY PATH after its checks, so it follows a link swapped in at any folder above (measured). Here:
    /// 1. The base is opened and held (`open`, nothing created).
    /// 2. `<name>` is looked at through the base's descriptor: a link or a non-folder refuses (M29); a missing one leaves
    ///    only the registration naming `path`, which `HostGitWorktreeAdmin.prune` drops by descriptor (git's own
    ///    `worktree remove` of a missing folder).
    /// 3. The folder is opened (`O_NOFOLLOW`) and held, and its registration found by identity
    ///    (`HostGitWorktreeAdmin.registration`): none is git's "is not a working tree", a `locked` one git's "cannot
    ///    remove a locked working tree" (one `--force` does not override a lock, as in git).
    /// 4. The folder and everything below it are removed through descriptors
    ///    (`HostGitDescriptorFiles.removeTree(named:in:expected:)`, only while `<name>` is still it), then the registration
    ///    and its profile folder (`HostGitWorktreeAdmin.removeAdminDirectory`).
    /// The answer has git's shape: status 0, or 128 with git's wording. The location rule's refusal for `root` is thrown,
    /// as the runner threw it before. Windows: `git worktree remove --force` by path, as before.
    static func removeWorktree(git: GitRunner, root: String, path: String) async throws -> GitCommandResult {
        #if os(Windows)
        return try await git.run(["worktree", "remove", "--force", path], in: root)
        #else
        let name = HostPathBytes.lastComponent(path)
        guard HostPathBytes.isComponent(name), let parent = HostPathBytes.parent(path) else {
            throw HostGitRefusal.linkedFolder(.worktree)
        }
        let location = try projectLocation(root: root, args: ["worktree", "remove", "--force", path])
        let notWorktree = GitCommandResult(status: 128, stdout: "", stderr: "fatal: '\(path)' is not a working tree\n")
        func pruneMissing() -> GitCommandResult {
            let pruned = (try? HostGitWorktreeAdmin.prune(location: location, path: path, dataRoot: NucleicPaths.dataRoot))
            return pruned == true ? GitCommandResult(status: 0, stdout: "", stderr: "") : notWorktree
        }
        let base: HostGitHeldDirectory
        do {
            base = try open(parent, creating: false)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return pruneMissing()
        }
        var info = stat()
        guard let kernel = HostPathBytes.kernelPath(name) else { throw HostGitRefusal.linkedFolder(.worktree) }
        if fstatat(base.descriptor, kernel, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw HostGitRefusal.linkedFolder(.worktree) }
            return pruneMissing()
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw HostGitRefusal.linkedFolder(.worktree) }
        let folder: HostGitHeldDirectory
        do {
            folder = try base.openChild(named: name)
        } catch {
            throw HostGitRefusal.linkedFolder(.worktree)
        }
        #if DEBUG
        TestHooks.afterFolderCheck?(path)
        #endif
        let registration: (name: String, locked: Bool)?
        do {
            registration = try HostGitWorktreeAdmin.registration(location: location, worktree: folder.descriptor)
        } catch let refusal as HostGitLocationRefusal {
            // Round 6j (S6i-1; H3-D188): no repository is known here, so the route key of the project's folder stands in.
            throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: root))
        } catch {
            return GitCommandResult(
                status: 128, stdout: "", stderr: "fatal: '\(path)': the worktree registry could not be read\n")
        }
        guard let registration else { return notWorktree }
        guard !registration.locked else {
            return GitCommandResult(
                status: 128, stdout: "",
                stderr: "fatal: cannot remove a locked working tree;\nuse 'remove -f -f' to override or unlock first\n")
        }
        do {
            _ = try HostGitDescriptorFiles.removeTree(named: name, in: base.descriptor, expected: folder.identity)
        } catch let failure as SessionFileOpen.Failure where failure.code == ESTALE || failure.code == ENOTDIR {
            // Round 6f (review RA, S3-3): the folder was swapped for another, or for a link or file, after it was held
            // (nothing was removed). No Foundation text is shown: it is not Nucleic's wording and can name a path.
            return GitCommandResult(
                status: 128, stdout: "", stderr: "fatal: '\(path)' was replaced while it was being removed\n")
        } catch {
            return GitCommandResult(
                status: 128, stdout: "", stderr: "fatal: '\(path)' could not be removed completely\n")
        }
        do {
            try HostGitWorktreeAdmin.removeAdminDirectory(
                location: location, named: registration.name, dataRoot: NucleicPaths.dataRoot)
        } catch {
            // Round 6g (review RD, RD6f-9 b): the folder is gone; only its registration stayed. Said as such, never as
            // "replaced" (an errno of the registration's removal is not the folder's).
            return GitCommandResult(
                status: 128, stdout: "",
                stderr: "fatal: '\(path)' was removed, but its registration in the repository couldn't be removed\n")
        }
        return GitCommandResult(status: 0, stdout: "", stderr: "")
        #endif
    }

    #if !os(Windows)
    /// The location rule's answer for the project at `root` (as the runner would give `git … in: root`); its refusal is
    /// thrown as the runner throws it, and "no repository" is git's own failure. A quarantined repository is refused
    /// as the runner refuses it (`quarantined`), so the removal that no longer runs git keeps that check.
    private static func projectLocation(root: String, args: [String]) throws -> HostGitLocation {
        switch HostGitLocationResolver.resolve(
            cwd: root, args: args, callerEnvironment: [:], trust: HostGitTrust.current)
        {
        case .success(.some(let location)):
            if HostGitQuarantine.contains(
                repositoryHash: HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory),
                commonDirectory: location.commonDirectory)
            {
                throw HostGitRefusal.quarantined(
                    repositoryHash: HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory))
            }
            return location
        case .success(.none):
            throw GitError.commandFailed(
                command: "git " + args.prefix(2).joined(separator: " "), status: 128,
                stderr: "fatal: not a git repository (or any of the parent directories): .git")
        case .failure(let refusal):
            // Round 6j (S6i-1; H3-D188): no repository is known here, so the route key of the project's folder stands in.
            throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: root))
        }
    }
    #endif

    /// Whether anything (a folder, a file, a link, dangling or not) exists at `path` (`lstat`, never following it).
    private static func entryExists(_ path: String) -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: path)
        #else
        var info = stat()
        return lstat(path, &info) == 0
        #endif
    }
}
