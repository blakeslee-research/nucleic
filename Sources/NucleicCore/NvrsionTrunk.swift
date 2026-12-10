import Foundation
import HydrangeaCore
#if os(Linux)
@_spi(HostSafety) import HydrangeaHostSafety
#endif

// os.Logger on Darwin; the stderr shim in LinuxSupport.swift elsewhere.
#if canImport(os)
import os
#endif

/// nvrsion lifecycle tracing (NVRSION). Every trunk ensure / land / reground is logged so a
/// stuck edit can be diagnosed from `log stream --predicate 'subsystem == "com.nucleic"'`
/// (category "nvrsion"). Paths + session ids are `.public` (a local project's own data).
let nvrsionLog = Logger(subsystem: "com.nucleic", category: "nvrsion")

/// Outcome of landing one edit into the trunk (NVRSION §3).
public enum NvrLandResult: Sendable, Equatable {
    /// Committed — `sha` is the new trunk HEAD.
    case landed(sha: String)
    /// Nothing to commit (the edit left the file identical to HEAD) — treated as success.
    case noop
    /// The pre-land hook rejected the edit (NVRSION §5); `stderr` is fed back to the agent.
    /// (Wired in Phase D; defined here so the contract is stable.)
    case rejected(String)
    /// Git failed (after retries) — the edit stays on disk uncommitted; lock kept.
    case failed(String)
}

/// Outcome of promoting the trunk into the real base branch (NVRSION §6).
public enum NvrPromoteResult: Sendable, Equatable {
    /// The trunk's accumulated work was squashed into `base` as one commit (`sha`).
    case promoted(sha: String)
    /// The trunk already matches `base` — nothing to promote.
    case nothingToPromote
    /// The squash into `base` conflicted (e.g. the base was edited outside the trunk); `files` list it.
    case conflicted([String])
    case failed(String)
}

/// Outcome of `promoteSessionToBranch` — a session's trunk content committed onto a **new branch**
/// off `base`'s tip, for the PR ship path (NVRSION §6: never an agent push/PR directly onto the
/// real branch, but a side branch a human reviews via PR is not that).
public enum NvrPromoteToBranchResult: Sendable, Equatable {
    /// The session's files landed as one commit (`sha`) on the newly created `branch`.
    case promoted(branch: String, sha: String)
    /// This session has nothing on the trunk beyond what `base` already has — nothing to promote.
    case nothingToPromote
    /// Same guard as `promoteSession`: one of this session's files diverged from `base` outside the
    /// trunk since the fork; `files` list it.
    case conflicted([String])
    case failed(String)
}

/// Host-side coordinator for the shared **nvrsion trunk** (NVRSION §2–3). Owns the single
/// `nucleic/trunk` checkout for a project and lands each *completed* edit into it as a
/// **path-scoped** commit. The host performs every commit (the agent only writes the file, which
/// the virtiofs mount reflects on the host), so lock release is **host-certain** — there is no
/// landing-detection poll, and "committed ≠ landed" can't strand a lock (NVRSION §4).
///
/// Although an `actor`, git work suspends at `await`, and Swift actors are *reentrant* — two
/// `land`s would otherwise interleave their `add`+`commit` on the one shared `.git/index`. So an
/// explicit serial gate (`withGate`) makes the add→commit sequence atomic against any other trunk
/// op; the agent's own in-container git can still race the index, handled by bounded retry.
public actor NvrsionTrunk {
    private let git: GitRunner

    public init(git: GitRunner = GitRunner()) { self.git = git }

    /// Trailer crediting Nucleic as a co-author on every trunk commit. For a **Nucleic-managed key**
    /// the commit's author/committer are *also* set to the Managed Git identity (via `commitConfig`),
    /// so Nucleic is both author and co-author; for every other credential mode the author/committer
    /// stay the human's own git identity (inherited from the repo's `user.name`/`.email`) with Nucleic
    /// recorded only alongside. GitHub recognizes `Co-authored-by:` and shows Nucleic as a co-author.
    static let coauthorTrailer = "Co-authored-by: \(ManagedGitIdentity.authorLine)"

    // MARK: Serial gate (reentrancy-safe actor mutex)

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquireGate() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func releaseGate() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    /// Run `body` with exclusive access to this trunk's git index (serializes add+commit etc.).
    private func withGate<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquireGate()
        do { let r = try await body(); releaseGate(); return r }
        catch { releaseGate(); throw error }
    }

    // MARK: State

    /// Trunk checkouts already ensured this run (idempotence), keyed by trunk path.
    private var ensured: Set<String> = []
    /// `observed[session][path]` = the trunk blob sha the session last had for `path` — drives the
    /// on-grant re-ground decision (NVRSION §3.2). Absent path → `""`.
    private var observed: [SessionID: [String: String]] = [:]
    /// Round 6e (review B1): the trunk's branch as the app's own records named it (`nvrsion.trunkBranch`, given to
    /// `ensureTrunk`, `recover` and the promotions), by trunk path: the branch a landing may move when its caller does
    /// not pass one. Never read from the trunk's HEAD.
    private var trunkBranches: [String: String] = [:]

    // MARK: Ensure the trunk worktree exists (NVRSION §2)

    /// Idempotently ensure `<repo>/.nucleic/trunk` is a worktree checked out on `trunkBranch`,
    /// forking it from `base` when the branch is new. Safe to call on every nvrsion session create.
    public func ensureTrunk(root: String, trunkPath: String, trunkBranch: String, base: String) async throws {
        trunkBranches[trunkPath] = trunkBranch
        if ensured.contains(trunkPath) { return }
        try await withGate {
            if ensured.contains(trunkPath) { return }
            let dotGit = (trunkPath as NSString).appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: dotGit) {
                ensured.insert(trunkPath)
                nvrsionLog.info("nvrsion ensureTrunk reuse path=\(trunkPath, privacy: .public)")
                return
            }
            let parent = (trunkPath as NSString).deletingLastPathComponent
            // Round 6d (delta review 9 F1): `<repo>/.nucleic` is reached without a link below an agent-writable root,
            // or the trunk's worktree would be created wherever the link points; its missing folders are made without
            // following one. A refusal throws M29 (the caller's `ensure-failed` path). Round 6e (review B8): with the
            // trunk's own text (`.trunk`), not the chat-worktree one.
            do {
                try WorktreeFolders.prepare(parent)
            } catch HostGitRefusal.linkedFolder {
                throw HostGitRefusal.linkedFolder(.trunk)
            }
            // Drop any stale worktree registration for this path before re-adding: only the admin directory whose
            // `gitdir` names this path, and only when the path is gone, through descriptors (host-git plan, 3.12.4).
            // No host `worktree prune`: it follows a linked `<C>/worktrees` and removes every stale entry it finds.
            // Best-effort as before; a location that does not pass is refused by the runner at the `worktree add`.
            if case .success(.some(let location)) = HostGitLocationResolver.resolve(
                cwd: root, args: ["worktree", "add"], callerEnvironment: [:], trust: HostGitTrust.current)
            {
                _ = try? HostGitWorktreeAdmin.prune(
                    location: location, path: trunkPath, dataRoot: NucleicPaths.dataRoot)
            }
            let trunk = try Self.operand(trunkBranch)
            let branchExists = (try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(trunk)^{commit}"], in: root))?.ok == true
            let args = branchExists
                ? ["worktree", "add", "--end-of-options", trunkPath, trunk]
                : ["worktree", "add", "-b", trunk, "--end-of-options", trunkPath, try Self.operand(base)]
            // Round 6e (worker E-fd, section 6.1): the trunk's folder is made by the app inside the held `<repo>/.nucleic`
            // and git is started in it by descriptor (`WorktreeFolders.addWorktree`); `args` stays for the error text. On a
            // failure the helper has already undone the folder and its registration.
            let res: GitCommandResult
            do {
                res = try await WorktreeFolders.addWorktree(
                    git: git, root: root, path: trunkPath, options: branchExists ? [] : ["-b", trunk],
                    commitish: branchExists ? [trunk] : [try Self.operand(base)])
            } catch HostGitRefusal.linkedFolder {
                throw HostGitRefusal.linkedFolder(.trunk)
            }
            guard res.ok else {
                nvrsionLog.error("nvrsion ensureTrunk FAILED path=\(trunkPath, privacy: .public) stderr=\(res.stderr, privacy: .public)")
                throw GitError.commandFailed(
                    command: "git " + args.joined(separator: " "), status: res.status, stderr: res.stderr)
            }
            ensured.insert(trunkPath)
            nvrsionLog.notice("nvrsion ensureTrunk created path=\(trunkPath, privacy: .public) branch=\(trunkBranch, privacy: .public) base=\(base, privacy: .public)")
        }
    }

    // MARK: Land one edit (NVRSION §3)

    /// Commit exactly `paths` (repo-relative) into the trunk as one path-scoped commit, attributed
    /// to `session`. Serialized; retries a few times if the agent's own git holds `.git/index.lock`
    /// or moves the trunk's branch between the staging and the swap that moves it. The commit is
    /// plumbing (`commit-tree` + `update-ref`), never a porcelain `commit`; a merge or cherry-pick in
    /// progress in the trunk refuses, as before. Returns `.landed`/`.noop` on success (lock may
    /// release), or `.failed` (lock kept).
    ///
    /// `prelandHook` (NVRSION §5), when set, runs on the edited files *before* the commit; a non-zero
    /// exit returns `.rejected` so the edit does **not** land (its content stays on disk, lock kept).
    /// The hook runs OUTSIDE the index gate (it only reads files), so a slow hook can't wedge other
    /// sessions' lands — only its own edit waits.
    ///
    /// Round 6e (review B1): the commit moves exactly `refs/heads/<trunkBranch>` (the trunk's branch as the app's records
    /// name it: `trunkBranch` when given, else the one `ensureTrunk`, `recover` or a promotion recorded for this trunk in
    /// this run), after checking that the trunk's HEAD names it; HEAD is never followed. With no branch known the landing
    /// is refused (`.failed`, with a text that says what to do).
    public func land(
        trunkPath: String, session: SessionID, paths: [String], message: String,
        prelandHook: String? = nil, trunkBranch given: String? = nil
    ) async -> NvrLandResult {
        let specs = paths.filter { !$0.isEmpty }
        guard !specs.isEmpty else { return .noop }
        guard let trunkBranch = given ?? trunkBranches[trunkPath] else {
            nvrsionLog.error("nvrsion land REFUSED session=\(session.rawValue, privacy: .public) why=no-trunk-branch")
            return .failed(Self.unknownTrunkBranchText)
        }
        let expecting = HostGitPlumbingCommit.ExpectedHead.branch(trunkBranch)
        if let prelandHook {
            let (passed, output) = await runPrelandHook(prelandHook, trunkPath: trunkPath, paths: specs)
            if !passed {
                nvrsionLog.notice("nvrsion preland REJECT session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public)")
                return .rejected(output.isEmpty ? "pre-land check failed" : output)
            }
        }
        return await withGate {
            // Commit trunk snapshots as the Managed Git identity, signed with the Managed Git key when
            // one is configured; otherwise keep them explicitly unsigned (`.forceOff`) so a per-edit
            // land stays fast and can't be blocked/slowed by the user's ambient signing config. A
            // managed-key project never falls through to the host's own signing key. Built once and
            // reused across the retry attempts; the temp key is shredded on exit.
            let (commitFlags, commitEnv, commitCleanup) =
                GitHubCredentialProvisioner.commitConfig(unsignedFallback: .forceOff)
            defer { commitCleanup() }
            let git = self.git
            // The message exactly as `commit -m <message> -m <trailers>` recorded it (git's whitespace
            // cleanup), and that commit's reflog text. The trailers are a message paragraph, never
            // `--trailer` (H3-D24): see ``trailerParagraph(_:)``.
            // Round 6d: the message, the reflog text, the commit object (and its signing) and the swap are the app's one
            // plumbing commit's (`HostGitPlumbingCommit`), moved out of this file unchanged.
            let text = HostGitPlumbingCommit.committedMessage([
                message,
                Self.trailerParagraph(["Nucleic-Session: \(session.rawValue)", Self.coauthorTrailer]),
            ])
            let reflog = HostGitPlumbingCommit.reflogMessage(text)
            for attempt in 0..<3 {
                // Stage adds/mods/deletes scoped to these paths only — never another session's
                // in-flight file (the per-edit isolation that keeps trunk consistent).
                // `specs` is the turn's edited-file list and so unbounded (a codemod's rewrite, an
                // Orchestra fan-out): staging is cumulative, so `add` and `reset` split into batches
                // bounded by bytes and by count; the commit takes no pathspec at all.
                // Everything runs on a checked copy of the index (host-git plan, section 3.14): a
                // pathspec matches an index entry by prefix, so an entry `<spec>/../../<outside>`
                // would be hashed. No commit carries pathspecs (finding MF1 of the fourth H3
                // review), and no porcelain `commit` runs at all (finding MA of the fourth delta
                // review): `commit` reads `MERGE_HEAD`, `CHERRY_PICK_HEAD` and `MERGE_AUTOSTASH` from
                // the agent-writable admin directory (an agent-chosen author or second parent, an
                // agent-made stash applied to the trunk) and re-hashes every tracked file of the
                // stat-less second index. The commit object is made with `commit-tree` from the
                // second index's tree and the HEAD id the staging started from, and the branch moves
                // with `update-ref`, a compare-and-swap against that same id: a HEAD the agent moved
                // meanwhile fails the swap, and the landing is staged again from the new HEAD. The
                // work tree must still be the one checked before the staging (M3) for it to run.
                let outcome: LandingOutcome
                // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
                let checkedTrust = HostGitTrust.current
                let checkedProbe = await git.inertProbe(trust: checkedTrust)
                do {
                    outcome = try await HostGitStaging.withCheckedIndex(
                        workTree: trunkPath, trust: checkedTrust, dataRoot: NucleicPaths.dataRoot,
                        probe: checkedProbe
                    ) { (indexPath, beforeCommit) -> LandingOutcome in
                        // A merge or cherry-pick in progress in the trunk refuses, as the path-limited
                        // commit did; the commit below no longer reads those files at all.
                        if let refusal = Self.operationRefusal(trunkPath: trunkPath) {
                            throw LandingStepFailure(stderr: refusal, retry: false)
                        }
                        let staged = try await Self.stageLanding(
                            git: git, specs: specs, trunkPath: trunkPath, copy: indexPath, expecting: expecting)
                        try beforeCommit()
                        // The edit produced no net change vs HEAD (identical content) — fine.
                        if staged.tree == staged.headTree { return .unchanged }
                        let id = try await Self.plumbingCommit(
                            git: git, trunkPath: trunkPath, expecting: expecting, tree: staged.tree, head: staged.head,
                            message: text, reflog: reflog, commitFlags: commitFlags, commitEnv: commitEnv,
                            retryOnMove: true)
                        return .committed(id)
                    }
                } catch HostGitIndexRefusal.locked {
                    // The agent's own git held the real `index.lock` for the whole wait; retry.
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 60_000_000); continue }
                    nvrsionLog.error("nvrsion land FAILED session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) why=index.lock")
                    return .failed("another git process holds index.lock")
                } catch let failure as LandingStepFailure {
                    // A merge or cherry-pick in progress, a commit git refused to write (a signature
                    // that failed), or a HEAD that moved under the swap (retried): nothing moved, and
                    // the real index is untouched (the copy is not written back); lock kept.
                    if failure.retry && attempt < 2 {
                        try? await Task.sleep(nanoseconds: 60_000_000); continue
                    }
                    nvrsionLog.error("nvrsion land FAILED session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) stderr=\(failure.stderr, privacy: .public)")
                    return .failed(failure.stderr)
                } catch {
                    // A refused index or location, a staging step git refused (a path beyond a link,
                    // say), or a work tree changed between the staging and the commit: nothing was
                    // committed and the real index is untouched; lock kept.
                    nvrsionLog.error("nvrsion land REFUSED session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) why=\(String(describing: error), privacy: .public)")
                    return .failed(String(describing: error))
                }
                switch outcome {
                case .committed(let head):
                    await recordObserved(session: session, trunkPath: trunkPath, paths: specs)
                    nvrsionLog.notice("nvrsion land session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) sha=\(head, privacy: .public)")
                    return .landed(sha: head)
                case .unchanged:
                    await recordObserved(session: session, trunkPath: trunkPath, paths: specs)
                    return .noop
                }
            }
            return .failed("exhausted retries")
        }
    }

    /// Round 6e (review B1): the landing's refusal when no trunk branch is known for this trunk in this run.
    static let unknownTrunkBranchText = "Nucleic didn't commit this edit to the shared working copy: it doesn't know yet "
        + "which branch the working copy belongs to, so it doesn't move any. Restart the chat (or Nucleic), then try again."

    /// What `land`'s body ended with when it ran to the end.
    private enum LandingOutcome: Sendable {
        /// The trunk's branch now names this new commit.
        case committed(String)
        /// The staged tree is HEAD's own: nothing to commit.
        case unchanged
    }

    /// A step of `land` or `recover` after the staging that failed: git's own error text (or the old one, for a merge or
    /// cherry-pick in progress), and whether a fresh attempt may succeed (a compare-and-swap that lost to the agent).
    private struct LandingStepFailure: Error, Sendable {
        let stderr: String
        let retry: Bool
    }

    /// What `stageLanding` staged: the HEAD id it started from (resolved once, passed by id to every later step), that
    /// commit's tree, and the tree of `<copy>.only`.
    private struct StagedLanding: Sendable {
        let head: String
        let headTree: String
        let tree: String
    }

    /// `land`'s staging on the checked copy `copy` (host-git plan, section 3.14; finding MF1 of the fourth H3 review,
    /// finding MA of the fourth delta review). The second index is `<copy>.only`, an app-owned file in the copy's own
    /// folder that `HostGitStaging.withCheckedIndex` removes with the copy on every path. Each step's exit status is
    /// checked; a failure throws `GitError.commandFailed` and nothing is committed.
    ///
    /// 0. `rev-parse --verify HEAD^{commit}`: the HEAD id, once. Every later step names that id, never `HEAD`, so the
    ///    tree read, the parent of the commit and the expected old value of the swap are one commit.
    /// 1. `read-tree <head>` into `<copy>.only` (git verifies a tree's names as it reads them).
    /// 2. `add -A -- <specs>` on `<copy>.only`: git's `add` refuses a pathspec beyond a symbolic link (exit 128), which
    ///    the path-limited commit it replaced never checked. `<copy>.only` is then HEAD with exactly the specs' paths
    ///    taken from the work tree: what `commit --only <specs>` built internally, minus its unchecked `lstat`. A spec
    ///    that names a submodule entry of `<copy>.only`, or a folder holding one, is never given to `add` (see the body):
    ///    such an `add` would run git inside the submodule.
    /// 3. `write-tree` of `<copy>.only`, then `reset -q <that tree> -- <specs>` on the copy, so that the copy written
    ///    back to the real index holds, for the specs' paths, exactly the entries the commit records (as the old partial
    ///    commit left it), and every other entry as it was (a path staged before and outside the specs stays staged).
    ///    `reset` reads only the tree and the copy; its refresh `lstat`s with git's leading-link check and writes no
    ///    object. It is not an `add` on the copy because that `add` fails for a spec that is in HEAD but neither in the
    ///    copy nor in the work tree (after the agent's own `git rm`), which the old partial commit committed as a deletion.
    /// 4. `rev-parse --verify <head>^{tree}`, for the caller's "nothing to commit".
    ///
    /// No step refreshes the stat-less `<copy>.only` (`write-tree` reads only the index and the objects), so no tracked
    /// file is re-read (finding SA). Pathspecs are literal (`GIT_LITERAL_PATHSPECS=1`) and follow `--`: a name that
    /// starts with `-` or holds `*` or `:(…)` magic is that name, never an option or a pattern. They travel in argv, in
    /// batches bounded by bytes (``specBatches(_:)``) and then by count (`checkedSpliced`): `add` and `reset` apply
    /// cumulatively, so batches change nothing.
    private static func stageLanding(
        git: GitRunner, specs: [String], trunkPath: String, copy: String,
        expecting: HostGitPlumbingCommit.ExpectedHead
    ) async throws -> StagedLanding {
        let only = copy + ".only"
        let literal = ["GIT_LITERAL_PATHSPECS": "1"]
        // Round 6e (review B1): the trunk's HEAD must name the trunk's branch (the app's record), read once; the id is
        // that branch's own ref, the parent and the swap's expected value.
        guard let head = try await HostGitPlumbingCommit.resolveExpectedHead(
            git: git, workTree: trunkPath, expecting: expecting, occasion: .turnEnd), !head.isEmpty
        else {
            throw GitError.commandFailed(command: "git rev-parse --verify HEAD^{commit}", status: 0, stderr: "no HEAD")
        }
        try await git.checked(["read-tree", head], in: trunkPath, env: ["GIT_INDEX_FILE": only])
        // Submodule entries (finding F2 of H3 part C's second fix round): an `add` whose pathspec names a submodule
        // entry, or a folder holding one (`.` included), runs `git status` inside the populated submodule with that
        // submodule's own config, so its filters would run on this Mac; an `add` of ordinary files does not. So the
        // entries of mode 160000 in `<copy>.only` are listed first (`ls-files -s -z`, which starts no git of its own;
        // `<copy>.only` is the app's own file, so the list cannot change before the `add` reads it), and a spec that is
        // such a path, or a folder above one, is not given to `add`. A spec that is exactly a submodule's path whose
        // folder is gone stages the deletion, as `add` did there, by `update-index --force-remove`; any other such spec
        // keeps the entry as HEAD has it (a moved submodule pointer is not landed: an honest loss), with one log line.
        let listing = try await git.run(["ls-files", "-s", "-z"], in: trunkPath, env: ["GIT_INDEX_FILE": only])
        guard listing.ok else {
            throw GitError.commandFailed(command: "git ls-files -s -z", status: listing.status, stderr: listing.stderr)
        }
        // Records `<mode> <id> <stage>\t<path>`, NUL-terminated, cut at NUL BYTES and at the first tab byte (review 10
        // S2-6 and S2-10: a `Character` cut merged a name starting with a combining mark with what came before it). A
        // submodule name that is not UTF-8 could not be compared with the specs, so the landing is refused.
        var submodules: [String] = []
        for record in HostPathBytes.splitAtNUL(listing.stdout.utf8) {
            guard record.starts(with: Array("160000 ".utf8)), let tab = record.firstIndex(of: 0x09) else { continue }
            guard let name = HostPathBytes.validUTF8(record[(tab + 1)...]),
                  !name.unicodeScalars.contains("\u{FFFD}")
            else {
                throw LandingStepFailure(stderr: "fatal: a submodule entry's name is not UTF-8.\n", retry: false)
            }
            submodules.append(name)
        }
        // A spec as git reads a literal pathspec, cut at the byte `/` (review 10 S2-6: a `Character` cut kept
        // `a/\u{301}b` whole, so the spec `a` did not hold the submodule `a/\u{301}b` and `add -A -- a` staged into it):
        // `.` and empty components dropped, `..` taken back; nil when it climbs above the trunk (git refuses that spec
        // itself). "" is the whole tree.
        func normalized(_ spec: String) -> String? {
            HostPathBytes.lexicalComponents(spec)?.joined(separator: "/")
        }
        // Compared folded as well (letter case, Unicode normal form, APFS's `ſ`), so a spelling a case-insensitive disk
        // would take for the submodule's folder is left out too; the folded forms are compared by bytes, a component
        // boundary being the byte `/`. Only an exact (byte) match stages a deletion.
        func folded(_ path: String) -> [UInt8] { HostPathBytes.apfsFoldKey(path).bytes }
        func holds(_ folder: [UInt8], _ path: [UInt8]) -> Bool {
            folder.isEmpty || path == folder
                || (path.count > folder.count && path.starts(with: folder) && path[folder.count] == HostPathBytes.slash)
        }
        func folderIsGone(_ path: String) -> Bool {
            #if os(Windows)
            return !FileManager.default.fileExists(atPath: (trunkPath as NSString).appendingPathComponent(path))
            #else
            var info = stat()
            return lstat(trunkPath + "/" + path, &info) != 0
                && (errno == ENOENT || errno == ENOTDIR)
            #endif
        }
        var added = specs
        if !submodules.isEmpty {
            let foldedSubmodules = submodules.map(folded)
            added = []
            var deletions: [String] = []
            var leftOut = 0
            for spec in specs {
                guard let key = normalized(spec) else {
                    added.append(spec)
                    continue
                }
                let foldedKey = folded(key)
                if submodules.contains(where: { HostPathBytes.same($0, key) }), folderIsGone(key) {
                    deletions.append(key)
                } else if foldedSubmodules.contains(where: { holds(foldedKey, $0) }) {
                    leftOut += 1
                } else {
                    added.append(spec)
                }
            }
            for batch in specBatches(deletions) {
                try await git.checkedSpliced(
                    ["update-index", "--force-remove", "--"], batch, in: trunkPath, env: ["GIT_INDEX_FILE": only])
            }
            if leftOut > 0 {
                nvrsionLog.notice("nvrsion land: \(leftOut, privacy: .public) path(s) naming or holding a submodule left out of the landing")
            }
        }
        // `specBatches([])` is `[]`: with every spec left out no `add` runs at all (an `add -A` with no pathspec would
        // stage the whole tree).
        for batch in specBatches(added) {
            try await git.checkedSpliced(
                ["add", "-A", "--"], batch, in: trunkPath,
                env: literal.merging(["GIT_INDEX_FILE": only]) { _, index in index })
        }
        let tree = try await git.checked(["write-tree"], in: trunkPath, env: ["GIT_INDEX_FILE": only])
        guard !tree.isEmpty else {
            throw GitError.commandFailed(command: "git write-tree", status: 0, stderr: "no tree written")
        }
        for batch in specBatches(specs) {
            try await git.checkedSpliced(
                ["reset", "-q", tree, "--"], batch, in: trunkPath,
                env: literal.merging(["GIT_INDEX_FILE": copy]) { _, index in index })
        }
        let headTree = try await git.checked(["rev-parse", "--verify", "\(head)^{tree}"], in: trunkPath)
        return StagedLanding(head: head, headTree: headTree, tree: tree)
    }

    /// How many bytes of pathspecs one invocation may carry (note N2 of the fourth delta review). `GitRunner.batches`
    /// counts arguments only (`maxSpawnArguments` less the runner's slots, the bound `SpawnArgumentLimitTests` pins):
    /// 3,711 specs of 300 bytes are about 1.1 MB of argv, above macOS's 1 MiB `ARG_MAX`, which also holds the
    /// environment, the runner's pins and one pointer per argument, and the spawn fails with `E2BIG`. 256 KiB of specs
    /// leaves three quarters of the smallest `ARG_MAX` for the rest.
    private static let specBatchBytes = 256 * 1024

    /// `specs` split, in order, into runs of at most ``specBatchBytes`` (each spec counted with its NUL and its argv
    /// pointer); a single longer spec is a run of its own. `[]` for no specs.
    private static func specBatches(_ specs: [String]) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var bytes = 0
        for spec in specs {
            let size = spec.utf8.count + 1 + MemoryLayout<UnsafeRawPointer>.size
            if !current.isEmpty && bytes + size > specBatchBytes {
                batches.append(current)
                current = []
                bytes = 0
            }
            current.append(spec)
            bytes += size
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    /// `land`'s and `recover`'s commit after their staging: the commit object and the compare-and-swap of HEAD from
    /// `head`, both the app's one plumbing commit's (`HostGitPlumbingCommit.writeCommitObject` and `advanceHead`; round
    /// 6d moved the message clean-up, the reflog text and these two steps there unchanged). Signing: the old
    /// `signingArgument` read the last `commit.gpgsign` of `commitFlags` (always set under `.forceOff`); the shared
    /// function asks the runner (`HostGitHardening.signingDecision`), whose answer for flags that set `commit.gpgsign`
    /// is the same (`-S<key>` with the managed key the flags name, no flag otherwise), so landings and recoveries are
    /// signed exactly as before: they were not unsigned for a user who signs, because `.forceOff` turned the user's own
    /// signing off for porcelain as well. A failed `commit-tree` is `LandingStepFailure(retry: false)` with git's text; a
    /// lost swap is `LandingStepFailure(retry: retryOnMove)`.
    /// Round 6e (review B1): the swap is of `expecting`'s branch (`refs/heads/<trunk branch>`), never of `HEAD`; the
    /// caller checked HEAD once, before staging.
    private static func plumbingCommit(
        git: GitRunner, trunkPath: String, expecting: HostGitPlumbingCommit.ExpectedHead, tree: String, head: String,
        message: String, reflog: String, commitFlags: [String], commitEnv: [String: String], retryOnMove: Bool
    ) async throws -> String {
        let id: String
        do {
            id = try await HostGitPlumbingCommit.writeCommitObject(
                git: git, workTree: trunkPath, tree: tree, parent: head, message: message,
                commitFlags: commitFlags, commitEnvironment: commitEnv)
        } catch GitError.commandFailed(_, _, let stderr) {
            throw LandingStepFailure(stderr: stderr, retry: false)
        }
        #if DEBUG
        if let hook = HostGitPlumbingCommit.testBeforeSwap { await hook(trunkPath) }
        #endif
        do {
            try await HostGitPlumbingCommit.advanceHead(
                git: git, workTree: trunkPath, swapping: expecting, to: id, from: head, reflog: reflog)
        } catch let moved as HostGitPlumbingCommit.HeadMoved {
            throw LandingStepFailure(stderr: moved.stderr, retry: retryOnMove)
        }
        return id
    }

    /// `recover`'s whole-tree `add` on the checked copy `copy`, with no second git (finding MF4 of review 1). A
    /// whole-tree `add` runs `git status` inside every populated submodule the index has an entry for (finding F2 of H3
    /// part C's second fix round: `add_files_to_cache` overrides the submodule's `ignore` setting), under that
    /// submodule's own config, so its filters would run on this Mac. So the entries of mode 160000 in the copy are
    /// listed first (`ls-files -s -z`, which starts no git of its own; the copy is the app's own file, so the list cannot
    /// change before the `add` reads it), and each is left out of the `add` by a literal exclude pathspec,
    /// `:(exclude,literal)<name>`: a `*`, a `:(`, a `)`, a leading `-` or a line feed in the name is that name (V,
    /// 2.47.3). `GIT_LITERAL_PATHSPECS` is not set: it would take the magic itself as part of a name. Every other change
    /// is staged exactly as the whole-tree `add` staged it (V: the same entries). An entry whose folder is gone stages
    /// its deletion by `update-index --force-remove`, as `add` did there; any other submodule entry stays as the copy has
    /// it (a moved submodule pointer is not recovered: an honest loss, logged). The excludes must reach one `add`
    /// together (an `add` per batch would stage in one batch what another leaves out), so more than ``specBatchBytes``
    /// of them, or more than the runner's argument bound, refuses the recovery instead of splitting it; so does a
    /// submodule name git printed with bytes that are not UTF-8 (the decoded name would no longer match it).
    private static func stageWholeTree(git: GitRunner, trunkPath: String, copy: String) async throws {
        let env = ["GIT_INDEX_FILE": copy]
        let listing = try await git.run(["ls-files", "-s", "-z"], in: trunkPath, env: env)
        guard listing.ok else { throw LandingStepFailure(stderr: listing.stderr, retry: false) }
        // Records `<mode> <id> <stage>\t<path>`, NUL-terminated; a conflicted entry has up to three. Cut at NUL bytes and
        // at the first tab byte, names compared by bytes (round 6d, review 10 S2-10); a name that is not UTF-8 decodes
        // with U+FFFD and is refused below, as before.
        var submodules: [String] = []
        for record in HostPathBytes.splitAtNUL(listing.stdout.utf8) {
            guard record.starts(with: Array("160000 ".utf8)), let tab = record.firstIndex(of: 0x09) else { continue }
            let name = String(decoding: record[(tab + 1)...], as: UTF8.self)
            if !submodules.contains(where: { HostPathBytes.same($0, name) }) { submodules.append(name) }
        }
        guard !submodules.isEmpty else {
            try await git.checked(["add", "-A"], in: trunkPath, env: env)
            return
        }
        guard !submodules.contains(where: { $0.contains("\u{FFFD}") }) else {
            throw LandingStepFailure(stderr: "fatal: a submodule entry's name is not UTF-8.\n", retry: false)
        }
        var deletions: [String] = []
        var excludes: [String] = []
        for name in submodules {
            #if os(Windows)
            let gone = !FileManager.default.fileExists(atPath: (trunkPath as NSString).appendingPathComponent(name))
            #else
            var info = stat()
            let gone = lstat((trunkPath as NSString).appendingPathComponent(name), &info) != 0
                && (errno == ENOENT || errno == ENOTDIR)
            #endif
            if gone { deletions.append(name) } else { excludes.append(":(exclude,literal)" + name) }
        }
        for batch in specBatches(deletions) {
            try await git.checkedSpliced(["update-index", "--force-remove", "--"], batch, in: trunkPath, env: env)
        }
        guard !excludes.isEmpty else {
            try await git.checked(["add", "-A"], in: trunkPath, env: env)
            return
        }
        let leading = ["add", "-A", "--", "."]
        let bytes = excludes.reduce(0) { $0 + $1.utf8.count + 1 + MemoryLayout<UnsafeRawPointer>.size }
        guard bytes <= specBatchBytes, leading.count + excludes.count <= GitRunner.maxArguments else {
            throw LandingStepFailure(
                stderr: "fatal: too many submodule entries to leave out of the recovery's add.\n", retry: false)
        }
        try await git.checked(leading + excludes, in: trunkPath, env: env)
        nvrsionLog.notice("nvrsion recover: \(excludes.count, privacy: .public) submodule path(s) left out of the recovery")
    }

    /// Review 1, MF6: a `merge` that is not a fast-forward runs `git stash create` first, which starts `git status`
    /// inside every populated submodule the index has an entry for. It runs on the app's checked copy of the index
    /// (section 3.14), passed as `GIT_INDEX_FILE`, as a landing stages: the runner's merge gate reads the very file git
    /// then reads, which only the app writes, and refuses a copy holding a submodule entry without `skip-worktree` (and
    /// any such merge without the copy); the body marks every gitlink of the copy that way for the merge
    /// (`withGitlinksShielded`), so a repository with submodules merges. The wrapper holds `<GIT_DIR>/index.lock` for the merge's duration and writes the copy back
    /// afterwards, a conflicted merge's unmerged entries included; git leaves `MERGE_HEAD`, `MERGE_MSG`, `SQUASH_MSG`
    /// and the conflict markers where it always does. git's result is returned as it came, a conflict's non-zero status
    /// included; a refusal throws. `cwd` is the work tree's top (the wrapper's work-tree guard).
    ///
    /// Round 6g (review RD, RD6f-4; H3-D143): with `check`, HEAD is read again INSIDE the wrapper, after
    /// `<GIT_DIR>/index.lock` is held and right before the merge (`HostGitPlumbingCommit.requireExpectedHead` at `cwd`: an
    /// inert `symbolic-ref`, no profile and no repository lock, so nothing re-enters the wrapper's lock). A refusal throws
    /// `HostGitUnexpectedHead` before git runs. The caller still checks the outcome after the call.
    private func mergeOnCheckedIndex(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        check: (site: String, expecting: HostGitPlumbingCommit.ExpectedHead, occasion: HostGitCommitOccasion)? = nil
    ) async throws -> GitCommandResult {
        try await mergeOnCheckedIndex(args, in: cwd, env: env, writingTree: false, check: check).result
    }

    /// ``mergeOnCheckedIndex(_:in:env:check:)``, and, when `writingTree`, `write-tree` of the SAME checked copy inside the
    /// wrapper (round 6e, review B2): the tree of exactly what the merge staged, from an index only the app writes (the
    /// real index's cache-tree, which an agent can forge, is not in the copy). Asked whatever the merge's status (a
    /// squash whose conflicts rerere resolved exits non-zero with everything staged); nil when `write-tree` fails
    /// (unmerged entries) or was not asked.
    private func mergeOnCheckedIndex(
        _ args: [String], in cwd: String, env: [String: String] = [:], writingTree: Bool,
        check: (site: String, expecting: HostGitPlumbingCommit.ExpectedHead, occasion: HostGitCommitOccasion)? = nil
    ) async throws -> (result: GitCommandResult, tree: String?) {
        let runner = self.git
        // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
        let checkedTrust = HostGitTrust.current
        return try await HostGitStaging.withCheckedIndex(
            workTree: cwd, trust: checkedTrust, dataRoot: NucleicPaths.dataRoot,
            probe: await runner.inertProbe(trust: checkedTrust)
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
                guard writingTree else { return (result, nil) }
                let written = try await runner.run(["write-tree"], in: cwd, env: copy)
                let tree = written.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return (result, written.ok && !tree.isEmpty ? tree : nil)
            }
        }
    }

    /// Review 1, SF3: a branch name, ref or commit id from the repository, the project's settings or a session record,
    /// checked before it reaches git as an operand: empty, or starting with `-` (git would read it as an option wherever
    /// no end-of-options marker stands before it, and `checkout` accepts `--end-of-options` only from git 2.44.0), it is
    /// refused here, before any spawn. The calls that accept the marker (git 2.24.0 and later; `rev-parse` 2.30.0) also
    /// put `--end-of-options` before their first such operand.
    private static func operand(_ value: String) throws -> String {
        // The first BYTE (review 10 S5-5): `-\u{301}x` starts with `-` for git, though not as a Swift `Character`.
        guard !value.isEmpty, !HostPathBytes.startsWithDash(value) else {
            throw GitError.commandFailed(
                command: "git", status: 128,
                stderr: "Nucleic didn't pass \u{201C}\(value)\u{201D} to git: a name that starts with \u{201C}-\u{201D} would be read as an option.")
        }
        return value
    }

    /// The error the path-limited commit gave for a trunk in the middle of a merge or a cherry-pick (it refused both, and
    /// let a revert, or a rebase stopped without `CHERRY_PICK_HEAD`, go through), or nil. Looked for by existence only,
    /// with `fstatat` relative to the trunk's git directory opened by descriptor with the identity the resolver records
    /// for the location; nothing there is read. `commit-tree` reads none of these files, so a file planted after this
    /// look changes nothing in the commit; the look keeps the honest refusal. A location that cannot be resolved or
    /// opened refuses too (the wrapper would refuse it as well). Not covered: with the reftable backend git keeps
    /// `CHERRY_PICK_HEAD` in its ref store, where this look does not see it.
    ///
    /// Round 6d: the look itself is the app's one plumbing commit's (`HostGitPlumbingCommit.operationMarkers`, moved
    /// there unchanged); the answer here stays the landing's own (the old texts, and a revert or a rebase stopped without
    /// `CHERRY_PICK_HEAD` still lands), so this is not the shared refusal the chat commits use (M17).
    private static func operationRefusal(trunkPath: String) -> String? {
        guard let markers = HostGitPlumbingCommit.operationMarkers(workTree: trunkPath)?.markers else {
            return "fatal: cannot inspect the trunk's git directory.\n"
        }
        if markers.mergeHead { return "fatal: cannot do a partial commit during a merge.\n" }
        if markers.cherryPickHead {
            return markers.rebaseMerge
                ? "fatal: cannot do a partial commit during a rebase.\n"
                : "fatal: cannot do a partial commit during a cherry-pick.\n"
        }
        return nil
    }

    // MARK: Residue capture — raw-shell mutation backstop (NVRSION §3)

    /// Backstop for file mutations that never produced a `fileChange` event — a raw shell command
    /// (`sed -i`, `echo > file`, `tee`) that slipped past the structured-edit deny in exec/full-auto
    /// mode. Lands every worktree change currently visible in the trunk that ISN'T owned by another
    /// session, attributed to `session`, each as its own path-scoped commit — so nothing an agent
    /// changed is left untracked. `excluding` is the set of repo-relative paths held by OTHER
    /// sessions (their in-flight work), which must never be swept into this session's commit; the
    /// shared trunk is one working tree, so their dirty files are visible here too.
    ///
    /// Reuses `land` per path (its gate, retry, and idempotent `.noop`), so a file already committed
    /// by its structured `fileChange` is a harmless no-op. Returns the paths actually committed.
    public func landResidue(
        trunkPath: String, session: SessionID, excluding: Set<String>, message: String, trunkBranch: String? = nil
    ) async -> [String] {
        let dirty = await dirtyPaths(trunkPath: trunkPath)
        let candidates = dirty.subtracting(excluding).filter { !$0.isEmpty }.sorted()
        guard !candidates.isEmpty else { return [] }
        var landed: [String] = []
        for path in candidates {
            if case .landed = await land(
                trunkPath: trunkPath, session: session, paths: [path], message: message, trunkBranch: trunkBranch)
            {
                landed.append(path)
            }
        }
        return landed
    }

    /// Repo-relative paths currently dirty in the trunk worktree: tracked files modified or deleted
    /// vs HEAD, plus new untracked files that aren't gitignored (so build artifacts — the common
    /// legitimate shell output — are never captured). NUL-delimited so odd filenames survive.
    private func dirtyPaths(trunkPath: String) async -> Set<String> {
        func nulPaths(_ args: [String]) async -> [String] {
            // Cut at NUL bytes (round 6d, review 10 S2-10). Round 6e (review B4): read as bytes; only an entry that is
            // really not UTF-8 is left out (logged, counted), the others still land. Before, one name holding U+FFFD (a
            // valid name) made the whole backstop land nothing, silently.
            guard let res = try? await GitNameList.runRaw(git: git, args, in: trunkPath), res.ok else { return [] }
            let listing = GitNameList.listing(res.stdout)
            GitNameList.noteSetAside(listing, command: args.prefix(2).joined(separator: " "))
            return listing.names
        }
        var paths = Set(await nulPaths(["diff", "--name-only", "-z", "HEAD"]))
        paths.formUnion(await nulPaths(["ls-files", "--others", "--exclude-standard", "-z"]))
        return paths
    }

    // MARK: Launch crash-recovery (NVRSION §8)

    /// Ensure the trunk exists, then commit any uncommitted residue a crash mid-edit may have left
    /// on it (the agent wrote a file but the app died before the `.fileChange` landed it), so the
    /// trunk starts each run clean and nothing is silently lost. Best-effort — failures only log.
    public func recover(root: String, trunkPath: String, trunkBranch: String, base: String) async {
        trunkBranches[trunkPath] = trunkBranch
        do {
            try await ensureTrunk(root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base)
        } catch {
            nvrsionLog.error("nvrsion recover ensure-failed path=\(trunkPath, privacy: .public)")
            return
        }
        await withGate {
            // Clear any stray in-progress merge first. A crash mid-promote (or the pre-fix wedge)
            // can leave the trunk with MERGE_HEAD + conflict markers; without this, the `add -A` +
            // whole-index commit below would bake those markers into trunk history. `merge --abort`
            // restores the working tree to HEAD (no commits touched) — the half-merge is recoverable
            // from {trunk HEAD, base} on the next promote's resync — and is a harmless no-op when no
            // merge is in progress. Genuine uncommitted residue is then re-landed normally below.
            // Round 6d (delta review 8 F1): only when a merge is in progress. Round 6e (review B5): ended with
            // `reset --merge` (`HostGitPlumbingCommit.endAppMerge`), the trunk being the app's own worktree whose merges
            // are the app's resyncs: the result is `merge --abort`'s (V 2.47.3: unstaged changes the merge did not touch
            // stay, and are landed below as residue), except that an autostash beside it, honest or planted, is only
            // STORED in the stash list (as `autostash`), never applied. Before, the runner refused the abort for the
            // autostash and every landing of every chat stayed blocked across launches.
            if await GitOperationSafety.probe(trunkPath, git: git).mergeHead != nil {
                do {
                    _ = try await HostGitPlumbingCommit.endAppMerge(git: git, in: trunkPath)
                } catch {
                    // As before: a failed end is not fatal here; a merge still in progress refuses the commit below.
                    nvrsionLog.error("nvrsion recover merge not ended path=\(trunkPath, privacy: .public)")
                }
            }
            let status = (try? await git.run(["status", "--porcelain"], in: trunkPath))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !status.isEmpty else { return }
            // Same commit config as `land`: the Managed Git identity + key when configured, otherwise
            // deterministically unsigned (`.forceOff`), never the host's own signing key.
            let (commitFlags, commitEnv, commitCleanup) =
                GitHubCredentialProvisioner.commitConfig(unsignedFallback: .forceOff)
            defer { commitCleanup() }
            // The unscoped add runs on a checked copy of the index (host-git plan, section 3.14),
            // passed as `GIT_INDEX_FILE`; the commit is made only when the work tree is still the one
            // checked before the add (M3). As in `land`, no porcelain `commit` runs (finding MA of
            // the fourth delta review): this commit concludes no operation (the merge was aborted
            // above, and a merge or cherry-pick still in progress refuses, as a landing does), so it
            // is `write-tree` of the copy, `commit-tree` with HEAD's id as the one parent, and
            // `update-ref` swapping HEAD from that same id. Trailers as a paragraph (H3-D24).
            let runner = self.git
            let text = HostGitPlumbingCommit.committedMessage([
                "nvrsion: recovered uncommitted work after restart",
                Self.trailerParagraph(["Nucleic-Recovery: 1", Self.coauthorTrailer]),
            ])
            let reflog = HostGitPlumbingCommit.reflogMessage(text)
            let committed: Bool
            // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
            let checkedTrust = HostGitTrust.current
            let checkedProbe = await runner.inertProbe(trust: checkedTrust)
            do {
                committed = try await HostGitStaging.withCheckedIndex(
                    workTree: trunkPath, trust: checkedTrust, dataRoot: NucleicPaths.dataRoot,
                    probe: checkedProbe
                ) { (indexPath, beforeCommit) -> Bool in
                    if let refusal = Self.operationRefusal(trunkPath: trunkPath) {
                        throw LandingStepFailure(stderr: refusal, retry: false)
                    }
                    let staging = ["GIT_INDEX_FILE": indexPath]
                    // Round 6e (review B1): HEAD must name the trunk's branch (`trunkBranch`, the app's record); the
                    // parent is that branch's own ref, and only that ref moves.
                    let expecting = HostGitPlumbingCommit.ExpectedHead.branch(trunkBranch)
                    guard let head = try await HostGitPlumbingCommit.resolveExpectedHead(
                        git: runner, workTree: trunkPath, expecting: expecting, occasion: .turnEnd)
                    else { throw LandingStepFailure(stderr: "the trunk's branch names no commit", retry: false) }
                    try await Self.stageWholeTree(git: runner, trunkPath: trunkPath, copy: indexPath)
                    let tree = try await runner.checked(["write-tree"], in: trunkPath, env: staging)
                    try beforeCommit()
                    let headTree = try await runner.checked(
                        ["rev-parse", "--verify", "--end-of-options", "\(head)^{tree}"], in: trunkPath)
                    // Nothing to commit (what `commit` refused as "nothing to commit"): the copy, with the
                    // add's stat data, is still written back.
                    guard !tree.isEmpty, tree != headTree else { return false }
                    _ = try await Self.plumbingCommit(
                        git: runner, trunkPath: trunkPath, expecting: expecting, tree: tree, head: head, message: text,
                        reflog: reflog, commitFlags: commitFlags, commitEnv: commitEnv, retryOnMove: false)
                    return true
                }
            } catch let failure as LandingStepFailure {
                nvrsionLog.error("nvrsion recover FAILED path=\(trunkPath, privacy: .public) stderr=\(failure.stderr, privacy: .public)")
                return
            } catch {
                nvrsionLog.error("nvrsion recover REFUSED path=\(trunkPath, privacy: .public) why=\(String(describing: error), privacy: .public)")
                return
            }
            guard committed else { return }
            nvrsionLog.notice("nvrsion recovered dirty trunk path=\(trunkPath, privacy: .public)")
        }
    }

    // MARK: Re-ground on grant (NVRSION §3.2)

    /// The nvrsion update-on-grant: did any of `files` move in the trunk since `session` last had
    /// them? `.clean` on first acquaintance (matching LOCKING §4.5: re-ground only fires when a file
    /// the session *already had* advanced), else `.changed` so the host tells the agent to re-read.
    public func regroundOnGrant(
        trunkPath: String, session: SessionID, files: [String]
    ) async -> LockUpdateResult {
        let specs = files.filter { !$0.isEmpty }
        guard !specs.isEmpty else { return .clean }
        return await withGate {
            var moved: [String] = []
            for f in specs {
                // Can't read the trunk's sha: can't prove the file unchanged, so tell the agent to
                // re-read, and leave the recorded observation alone rather than overwrite it with a guess.
                guard let cur = await blobSha(trunkPath: trunkPath, path: f) else {
                    moved.append(f)
                    continue
                }
                if let last = observed[session]?[f], last != cur { moved.append(f) }
                observed[session, default: [:]][f] = cur  // now the session has seen the current content
            }
            if moved.isEmpty { return .clean }
            nvrsionLog.notice("nvrsion reground session=\(session.rawValue, privacy: .public) files=\(moved.joined(separator: ","), privacy: .public)")
            return .changed(files: moved, diff: "")  // empty diff → the host's notice says "re-read"
        }
    }

    /// Forget a finished session's observed-sha state (called on release-all / lifecycle).
    public func forget(_ session: SessionID) {
        observed[session] = nil
    }

    // MARK: Promotion workspaces (NVRSION §6, D9)

    /// Where promotions build: `<repo>/.nucleic/promotions/<operation id>`, one private detached
    /// worktree per promotion (see ``GitPromotion``). Never a user checkout and never reused, so no
    /// promotion has to guess what an earlier or aborted one left behind.
    private func promotionsParentPath(trunkPath: String) -> String {
        ((trunkPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("promotions")
    }

    /// The reused worktrees earlier builds kept at `<repo>/.nucleic/promote` and
    /// `<repo>/.nucleic/promote-branch`. They are never reused or force-cleaned any more; the
    /// branch one is only adopted (plain, non-forced `git worktree remove`) when it still holds
    /// the promotion branch checked out.
    private func legacyPromotionPaths(trunkPath: String) -> [String] {
        let parent = (trunkPath as NSString).deletingLastPathComponent as NSString
        return [parent.appendingPathComponent("promote"), parent.appendingPathComponent("promote-branch")]
    }

    private var promotions: GitPromotion { GitPromotion(git: git) }

    private func promotionRequest(
        _ flavor: GitOperationRecord.PromotionState.Flavor, root: String, trunkPath: String,
        trunkBranch: String, base: String, branchName: String? = nil
    ) -> GitPromotion.Request {
        GitPromotion.Request(
            flavor: flavor, root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base,
            branchName: branchName, workspaceParent: promotionsParentPath(trunkPath: trunkPath),
            legacyWorkspaces: legacyPromotionPaths(trunkPath: trunkPath))
    }

    /// A refusal or failure as the text a promotion's `.failed` carries.
    private static func describe(_ error: Error) -> String { String(describing: error) }

    // MARK: Running change summary (NVRSION §6)

    /// Sidecar file holding the trunk's running change summary: `<repo>/.nucleic/trunk-summary`, a
    /// plain-text sibling of the trunk/promote worktrees (so it persists across restarts and is
    /// never itself committed into the trunk). One per project — there is one trunk per project.
    private func summaryFilePath(trunkPath: String) -> String {
        ((trunkPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("trunk-summary")
    }

    /// The trunk's running summary of changes accumulated since its last promotion (NVRSION §6),
    /// or "" when none has been recorded yet. Read at promote time for the commit message, and
    /// before each fold so the next increment lays over the current text. A plain file read — no
    /// git, no index gate.
    ///
    /// Round 6i (part K, K-7): read link-free through the HELD sidecar folder (`SmallFileReads.readRegularFile`: the folder
    /// is opened from `/` following no link below an agent-writable root, the file is opened `O_NOFOLLOW | O_NONBLOCK` and
    /// must be a regular file of at most 1 MiB). A `.nucleic` folder that is a link, a summary that is a link, a FIFO or a
    /// folder, a file over the limit, or a missing one all read as "" (no summary). Never `String(contentsOfFile:)`.
    public func changeSummary(trunkPath: String) -> String {
        #if os(Windows)
        let text = (try? String(contentsOfFile: summaryFilePath(trunkPath: trunkPath), encoding: .utf8)) ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        let folder = summaryFolder(trunkPath: trunkPath)
        let text = (try? SmallFileReads.readRegularFile(
            named: Self.summaryFileName, inFolder: folder, limit: 1 << 20, finalLinkAllowed: false))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
        #endif
    }

    /// Persist the trunk's running change summary, replacing any prior text; an empty/blank
    /// `summary` clears it (deletes the sidecar). Folds are serialized per project by the caller
    /// (`AppStore`), so this needn't take the index gate — it touches only the sidecar file.
    ///
    /// Round 6i (part K, K-7): through the held sidecar folder, never by path. The folder (the parent of the trunk's
    /// folder: `<project>/.nucleic`) is opened with `HeldFolders.open(_, creatingMode: nil)` (nothing is made; a link
    /// anywhere below an agent-writable root, or a missing folder, writes and removes nothing); a blank summary
    /// `unlinkat`s the entry (a link there is removed as an entry, never followed); otherwise
    /// `HostGitDescriptorFiles.replaceFile` writes a temporary beside it and renames it over the name (a link at the name
    /// is replaced, not written through).
    public func recordChangeSummary(trunkPath: String, _ summary: String) {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        #if os(Windows)
        let path = summaryFilePath(trunkPath: trunkPath)
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        } else {
            try? trimmed.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #else
        guard let held = try? HeldFolders.open(summaryFolder(trunkPath: trunkPath), creatingMode: nil) else { return }
        withExtendedLifetime(held) {
            if trimmed.isEmpty {
                _ = unlinkat(held.descriptor, Self.summaryFileName, 0)
            } else {
                try? HostGitDescriptorFiles.replaceFile(
                    named: Self.summaryFileName, in: held.descriptor, contents: Data(trimmed.utf8), newFileMode: 0o644)
            }
        }
        #endif
    }

    /// Round 6i (K-7): the entry's name inside the sidecar folder.
    private static let summaryFileName = "trunk-summary"

    /// Round 6i (K-7): the folder that holds the sidecar (`summaryFilePath`'s parent).
    private func summaryFolder(trunkPath: String) -> String {
        (trunkPath as NSString).deletingLastPathComponent
    }

    // MARK: Promotion — trunk → base (NVRSION §6)

    /// Squash the trunk's accumulated work into the real `base` branch as one clean commit, then
    /// best-effort merge `base` back into the trunk so the next promotion is incremental. Conflicts
    /// (e.g. `base` edited outside the trunk) leave both branches untouched and are reported.
    ///
    /// The promotion is a journaled transaction (D9, ``GitPromotion``): the commit is built in a
    /// private detached worktree cut at `base`'s captured tip and published with a compare-and-swap
    /// (or a coordinated fast-forward of the checkout holding `base`), so neither the user's root
    /// nor any other checkout is the place work happens, and a checkout that holds `base` with
    /// uncommitted tracked changes, a half-finished merge or rebase, or an unreadable state refuses
    /// the promotion before anything is touched.
    public func promote(
        root: String, trunkPath: String, trunkBranch: String, base: String, message: String
    ) async -> NvrPromoteResult {
        do {
            return try await promoteJournaled(
                root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base, message: message)
        } catch {
            nvrsionLog.error("nvrsion promote FAILED base=\(base, privacy: .public) why=\(Self.describe(error), privacy: .public)")
            return .failed(Self.describe(error))
        }
    }

    /// `promote`, throwing only what a kill would leave (``GitOperationSimulatedCrash``, from the
    /// crash seam) or an unexpected error; refusals come back as `.failed`.
    func promoteJournaled(
        root: String, trunkPath: String, trunkBranch: String, base: String, message: String
    ) async throws -> NvrPromoteResult {
        trunkBranches[trunkPath] = trunkBranch  // round 6e: the app's record of the trunk's branch
        return try await withGate {
            // Read-only fast path: nothing to ship needs no worktree and no journal record.
            if let diff = try? await git.run(
                ["diff", "--quiet", "--end-of-options", "refs/heads/\(base)", try Self.operand(trunkBranch)], in: root),
                diff.status == 0 {
                return .nothingToPromote
            }
            let tx: GitPromotionTransaction
            do {
                tx = try await promotions.begin(promotionRequest(
                    .trunk, root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base))
            } catch let crash as GitOperationSimulatedCrash {
                throw crash
            } catch {
                return .failed(Self.describe(error))
            }
            let result = try await tx.run { tx in
                try await self.trunkPromotionBody(
                    tx, trunkBranch: trunkBranch, base: base, message: message)
            }
            if case .promoted(let sha) = result {
                await resyncTrunk(trunkPath: trunkPath, base: base, shipped: sha)
                // The trunk's accumulated work just shipped, so its running change summary is consumed —
                // clear it so the next promotion's message describes only the work landed after this one.
                recordChangeSummary(trunkPath: trunkPath, "")
                nvrsionLog.notice("nvrsion promote base=\(base, privacy: .public) sha=\(sha, privacy: .public)")
            }
            return result
        }
    }

    /// The whole-trunk squash, in the transaction's private worktree (HEAD at the captured base).
    private func trunkPromotionBody(
        _ tx: GitPromotionTransaction, trunkBranch: String, base: String, message: String
    ) async throws -> NvrPromoteResult {
        let dir = tx.workspacePath
        // Nothing to do when the trunk's content already equals base.
        guard let trunk = try? Self.operand(trunkBranch) else { return .failed("git did not run") }
        if let diff = try? await git.run(
            ["diff", "--quiet", "--end-of-options", tx.baseOID, trunk], in: dir), diff.status == 0 {
            return .nothingToPromote
        }
        // On the checked copy of the index (review 1, MF6): see `mergeOnCheckedIndex`. A refusal (the merge gate's, the
        // wrapper's, an autostash) is reported with its own text (delta review 8 F11), not as "git did not run".
        // Round 6e (review B2): the squash's tree is written inside the wrapper, from the checked copy (only the app writes
        // it), and the commit below takes that tree: the real index of `<C>/worktrees/gop-…`, which an agent can rewrite
        // (or give a forged cache-tree) after the write-back, is never what is committed.
        // Round 6h (review Z, Z6g-10; H3-D161): the squash names the trunk's commit, read here once, never the trunk
        // branch's name, which git would resolve again while it runs (a landing an agent adds in between is not promoted
        // unread). The promotion's message is the app's own (below), so nothing else changes.
        let trunkCommit: String
        do {
            // Round 6i (Z6h-5; H3-D182): `refs/heads/<trunk>^{commit}`, never the bare name (a tag of that name wins).
            trunkCommit = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "refs/heads/\(trunk)^{commit}"], in: dir,
                outputLimit: 4096)
        } catch let crash as GitOperationSimulatedCrash {
            throw crash
        } catch {
            return .failed(Self.describe(error))
        }
        let merge: GitCommandResult
        let squashTree: String?
        do {
            let squashed = try await mergeOnCheckedIndex(
                ["merge", "--squash", "--end-of-options", try Self.operand(trunkCommit)], in: dir, writingTree: true)
            merge = squashed.result
            squashTree = squashed.tree
        } catch let crash as GitOperationSimulatedCrash {
            throw crash
        } catch {
            return .failed(Self.describe(error))
        }
        let baseTree = (try? await git.checked(
            ["rev-parse", "--verify", "--end-of-options", "\(tx.baseOID)^{tree}"], in: dir)) ?? ""
        if !merge.ok {
            // A non-zero `merge --squash` means conflicts *occurred*. Two very different situations
            // produce it, told apart by the unmerged (`U`) file list:
            //
            //  • Files still in `U` → a genuine unresolved conflict (the base was edited outside the
            //    trunk). The private worktree is discarded with the transaction, so there is nothing
            //    to reset; surface the paths to resolve.
            //
            //  • No `U` files → every conflict was auto-resolved and staged (repo-wide `rerere` is on,
            //    so a recorded resolution replays here), yet `--squash` still exits non-zero merely
            //    because a conflict *happened*. That's a *resolved* merge, not a failure — fall
            //    through to the commit path so the resolution actually ships.
            // `-z`, cut at NUL bytes (delta review 8 F8, review 10 S3-2): a name git would have quoted is listed as itself.
            let conflicts = (try? await GitNameList.names(
                git: git, ["diff", "--name-only", "-z", "--diff-filter=U"], in: dir)) ?? []
            if !conflicts.isEmpty {
                nvrsionLog.error("nvrsion promote CONFLICT base=\(base, privacy: .public) files=\(conflicts.joined(separator: ","), privacy: .public)")
                return .conflicted(conflicts)
            }
            // No `U` files. Guard against a non-conflict merge error (unrelated histories, …)
            // masquerading as "resolved": those stage nothing. If the index is empty it's a real
            // failure — report it rather than committing an empty promotion. Round 6e (review B2): judged on the
            // copy's tree (an unmerged entry the real index hides still leaves no tree), not on the real index.
            if squashTree == nil || squashTree == baseTree {
                let why = merge.stderr.isEmpty ? "merge --squash failed with no changes staged" : merge.stderr
                nvrsionLog.error("nvrsion promote MERGE-FAIL base=\(base, privacy: .public) why=\(why, privacy: .public)")
                return .failed(why)
            }
            nvrsionLog.info("nvrsion promote: squash reported conflicts, all auto-resolved via rerere; committing staged resolution. base=\(base, privacy: .public)")
        }
        // --squash stages without committing; commit unless the squash was a no-op (round 6e: the copy's tree equals the
        // base's, where `diff --cached --quiet` asked the real index).
        guard let squashTree else { return .failed("merge --squash wrote no tree") }
        if squashTree == baseTree { return .nothingToPromote }
        // Commit the promotion as the Managed Git identity, signed with the configured Managed Git
        // key; otherwise keep it explicitly unsigned (`.forceOff`) so the user's ambient signing
        // config can't break/slow this commit (the prior always-off behavior), and a managed-key
        // project never falls through to the host's own signing key. NVRSION promotions become
        // real base-branch history, so they're in scope for signing + Nucleic attribution (the
        // per-edit trunk snapshots that `land` writes are too — those `commitConfig` calls match).
        let (commitFlags, commitEnv, commitCleanup) =
            GitHubCredentialProvisioner.commitConfig(unsignedFallback: .forceOff)
        defer { commitCleanup() }
        let head: String
        switch await Self.promotionCommit(
            git: git, in: dir, baseOID: tx.baseOID, expecting: tx.expectedHead, tree: squashTree,
            paragraphs: [message, Self.trailerParagraph(["Nucleic-Promote: 1", Self.coauthorTrailer])],
            commitFlags: commitFlags, commitEnv: commitEnv)
        {
        case .success(.committed(let id)): head = id
        case .success(.unchanged): return .nothingToPromote
        case .failure(let why): return .failed(why.text)
        }
        try await tx.recordCommit(head)
        do { try await tx.publish() } catch let crash as GitOperationSimulatedCrash {
            throw crash
        } catch {
            nvrsionLog.error("nvrsion promote NOT PUBLISHED base=\(base, privacy: .public) why=\(Self.describe(error), privacy: .public)")
            return .failed(Self.describe(error))
        }
        return .promoted(sha: head)
    }

    /// Round 6k (RJ2-3; H3-D225): whether a merge found in the trunk after the resync's own failed merge may be ended by
    /// the resync: only when the look made right before that merge is KNOWN clean (the checkout's identity was read, no
    /// blocker says `MERGE_HEAD` could not be read, and there was no `MERGE_HEAD`). A look that could not be made, or
    /// could not read `MERGE_HEAD`, is not "no merge was there"; ending a merge on that is ending an agent's.
    static func mayEndMerge(after look: GitOperationSafety.Probe) -> Bool {
        look.identity != nil
            && !look.blockers.contains(GitOperationSafety.mergeHeadUnreadable)
            && look.mergeHead == nil
    }

    /// Resync the trunk onto the new base so the next promotion squashes only NEW work (advances
    /// the merge-base). Transactional: a conflicting resync would leave MERGE_HEAD + markers in the
    /// trunk, and then every later per-edit `land` — a path-scoped (partial) commit — fails with
    /// "cannot do a partial commit during a merge", silently wedging the trunk. So on a non-clean
    /// result the merge this call started is aborted back to the trunk's own HEAD. No data is lost:
    /// the trunk keeps all its commits and base is untouched, and the only cost is the merge-base
    /// not advancing this round — the next promote re-squashes (idempotent, content-based).
    ///
    /// D9: a trunk that is already mid-operation or unreadable is not merged into — and nothing is
    /// aborted — because that state is not ours to resolve; and `--abort` runs only if this merge
    /// itself left `MERGE_HEAD`. A non-fast-forward resync writes a merge commit, so it takes the
    /// same commit config as the other `commit` sites: `.forceOff` included, so that without a
    /// managed key the merge stays deterministically unsigned rather than picking up the host's
    /// ambient signing key.
    private func resyncTrunk(trunkPath: String, base: String, shipped: String) async {
        let before = await GitOperationSafety.probe(trunkPath, git: git)
        guard before.isSettled else {
            nvrsionLog.notice("nvrsion promote resync skipped (trunk not settled: \(before.blockers.map(\.description).joined(separator: "; "), privacy: .public)) base=\(base, privacy: .public)")
            return
        }
        // Round 6f (review RB, RB-2; H3-D131): the trunk's HEAD is read again right before the porcelain merge, and must
        // still name the branch the app's own records give the trunk; `merge` follows HEAD, and an agent can re-point it
        // after the look above. A resync only advances the merge-base, so a trunk whose branch is unrecorded or whose HEAD
        // moved is left alone (one log line), never merged into. Round 6g (RD6f-4): the check runs under the checked-index
        // lock, and the outcome is checked after the merge (below), so a HEAD re-pointed in between is reported.
        guard let trunkBranch = trunkBranches[trunkPath] else {
            nvrsionLog.notice("nvrsion promote resync skipped (no recorded trunk branch) base=\(base, privacy: .public)")
            return
        }
        // Round 6g (review RD, RD6f-4; H3-D143): the base's commit the merge must bring into the trunk, read before it.
        // Round 6i (Z6h-5; H3-D182): that commit is `shipped`, the promotion commit the transaction published (the caller
        // passes it in); the base's name is never read again after the promotion (a tag of that name, or a base an agent
        // moved, would change what the trunk takes in). An id that cannot be an operand skips the resync.
        let baseCommit: String
        do {
            baseCommit = try Self.operand(shipped)
        } catch {
            nvrsionLog.notice("nvrsion promote resync skipped (shipped commit unusable) base=\(base, privacy: .public)")
            return
        }
        let (resyncFlags, resyncEnv, resyncCleanup) =
            GitHubCredentialProvisioner.commitConfig(unsignedFallback: .forceOff)
        defer { resyncCleanup() }
        // On the checked copy of the index (review 1, MF6): see `mergeOnCheckedIndex`. Round 6g (RD6f-4): the HEAD check
        // runs INSIDE the wrapper, after its lock (`check:`); its refusal skips the resync as before.
        // Round 6h (review Z, Z6g-10; H3-D161): the merge names `baseCommit`, the id read above, never the base's name;
        // the message is git's default wording for that name, given with `-m` (without git's " into <branch>" suffix).
        // Round 6j (Z6i-7; as H3-D183 for `updateFromParent`): a merge already there right before this call's own is not
        // this call's, so a failure below never ends it.
        #if DEBUG
        Self.testAfterResyncLook?(trunkPath)  // tests only (seam)
        #endif
        // Round 6k (RJ2-3; H3-D225): the whole look is kept, not only its `mergeHead`: a look that could not be made
        // (no identity) or could not read `MERGE_HEAD` says nothing about a merge already there, so it never lets the
        // failure path below end one.
        let lookBefore = await GitOperationSafety.probe(trunkPath, git: git)
        var resync: GitCommandResult?
        do {
            resync = try await mergeOnCheckedIndex(
                resyncFlags + [
                    "merge", "--no-edit", "-m", "Merge branch '\(base)'", "--end-of-options", try Self.operand(baseCommit),
                ],
                in: trunkPath, env: resyncEnv,
                check: (site: "resyncTrunk",
                        expecting: HostGitPlumbingCommit.ExpectedHead.branch(trunkBranch),
                        occasion: HostGitCommitOccasion.promote))
        } catch is HostGitUnexpectedHead {
            nvrsionLog.notice("nvrsion promote resync skipped (trunk HEAD is not the recorded branch) base=\(base, privacy: .public)")
            return
        } catch {
            resync = nil
        }
        if resync?.ok == true {
            // Round 6g (RD6f-4): after the merge git reported done, the trunk's branch must hold the base's commit and the
            // trunk's HEAD must still name it. Otherwise M17c is posted (by the check) and one line logged; nothing is
            // undone (the promotion itself is published and concluded).
            do {
                _ = try await HostGitPlumbingCommit.requireExpectedOutcome(
                    git: git, workTree: trunkPath, expecting: .branch(trunkBranch), occasion: .promote,
                    rule: .contains(baseCommit, notEqual: nil))
            } catch {
                let why = error is HostGitUnexpectedHead ? "head-changed" : "unreadable"
                nvrsionLog.error("nvrsion promote resync not confirmed base=\(base, privacy: .public) why=\(why, privacy: .public)")
            }
        }
        if resync?.ok != true {
            if Self.mayEndMerge(after: lookBefore), await GitOperationSafety.probe(trunkPath, git: git).mergeHead != nil {
                // Round 6e (review B5): the merge this call started is ended with `reset --merge`: an autostash beside
                // it (planted, say) is stored in the stash list and never applied, so the trunk is never left mid-merge
                // for it (before: the runner refused `merge --abort`, and every landing failed until the user acted).
                do {
                    _ = try await HostGitPlumbingCommit.endAppMerge(git: git, in: trunkPath)
                } catch {
                    nvrsionLog.error("nvrsion promote resync merge not ended base=\(base, privacy: .public) why=\(String(describing: error), privacy: .public)")
                }
            } else if !Self.mayEndMerge(after: lookBefore) {
                nvrsionLog.notice("nvrsion promote resync left a merge it did not start, or could not look base=\(base, privacy: .public)")
            }
            nvrsionLog.notice("nvrsion promote resync skipped (trunk left clean at HEAD) base=\(base, privacy: .public) shipped=\(shipped, privacy: .public)")
        }
    }

    // MARK: Per-session promotion — ship one chat's work (NVRSION §6)

    /// What `promoteSession`/`promoteSessionToBranch` would ship for one chat.
    private enum SessionSelection {
        case nothing
        case conflicted([String])
        case failed(String)
        /// `names` is the chat's whole file set; `present` exist in the trunk, `absent` were deleted.
        case files(names: [String], present: [String], absent: [String])
    }

    /// The files `session` is the latest trunk author of among those where the trunk differs from
    /// `baseRev`, with the base-divergence guard applied. Read-only: refs and trees only, so it runs
    /// in any checkout of the repository (the transaction's worktree, or the root for the pre-check).
    ///
    /// - "Files the chat is latest author of": of the files where trunk differs from base, the ones
    ///   whose most-recent trunk commit carries this session's trailer. A file a *later* sibling
    ///   re-touched isn't this chat's to ship (that sibling will ship it); a file composed of this
    ///   chat's edit *over* an earlier sibling's already-landed edit ships whole — safe, because the
    ///   lock invariant means every earlier edit to it was already complete before this chat took it.
    /// - The one refusal is `.conflicted`: a file whose `base` side was edited **outside** the trunk
    ///   since the fork (a hand commit on the real branch). Overwriting it would clobber that edit,
    ///   so we decline and report it.
    private func selectSessionFiles(
        baseRev: String, trunkBranch: String, session: SessionID, in dir: String
    ) async -> SessionSelection {
        guard let trunkBranch = try? Self.operand(trunkBranch), let baseRev = try? Self.operand(baseRev) else {
            return .failed("git did not run")
        }
        // No trunk branch yet (no session has landed) ⇒ nothing this chat could have shipped.
        let exists = (try? await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(trunkBranch)^{commit}"], in: dir))?.ok == true
        guard exists else { return .nothing }

        // The unshipped files: where the trunk's tree differs from base. (`--no-renames` keeps a
        // rename as delete+add so per-file attribution stays simple.) None ⇒ trunk already shipped.
        // Round 6d (delta review 8 F8, review 10 S3-2): `-z`, cut at NUL bytes. Without it a name with a non-ASCII byte,
        // a tab or a line feed came back quoted, matched nothing later and was never attributed or shipped. A name that
        // is not UTF-8 refuses the selection visibly; a diff that exits non-zero is "nothing", as before.
        // Round 6e (review B4): read as bytes; a name holding U+FFFD is an ordinary name (round 6d refused the whole
        // selection for it, for every chat), and only an entry that is really not UTF-8 is left out (logged, counted):
        // it cannot be passed back to git, so no chat's promotion ships it.
        let unshipped: [String]
        do {
            let diff = try await GitNameList.runRaw(
                git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", baseRev, trunkBranch], in: dir)
            if diff.ok {
                let listing = GitNameList.listing(diff.stdout)
                GitNameList.noteSetAside(listing, command: "diff --name-only")
                unshipped = listing.names
            } else {
                unshipped = []
            }
        } catch {
            return .failed(Self.describe(error))
        }
        guard !unshipped.isEmpty else { return .nothing }

        // Of those, the files this chat is the *latest* trunk author of — its files to ship.
        // Round 6d (delta review 8 F5): one walk for many files, not one `log` per file (``sessionFileOwners``).
        let owners = await sessionFileOwners(trunkBranch: trunkBranch, paths: unshipped, in: dir, base: baseRev)
        let mine = unshipped.filter { owners[HostPathBytes.PathKey($0)]?.contains(session.rawValue) == true }
        guard !mine.isEmpty else { return .nothing }

        // Base-divergence guard: if any of this chat's files was edited on `base` *outside* the
        // trunk since the fork, a content overwrite would clobber that edit — decline and report it.
        // Common case (root untouched by agents, NVRSION §6): no divergence, so this is empty.
        let mergeBase = (try? await git.run(["merge-base", "--end-of-options", baseRev, trunkBranch], in: dir))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? baseRev
        let diverged = await divergedFiles(from: mergeBase, to: baseRev, paths: mine, in: dir)
        let conflicted = mine.filter { diverged.contains(HostPathBytes.PathKey($0)) }
        if !conflicted.isEmpty { return .conflicted(conflicted.sorted()) }

        let inTrunk = await presentFiles(in: trunkBranch, paths: mine, at: dir)
        var present: [String] = [], absent: [String] = []
        for f in mine {
            if inTrunk.contains(HostPathBytes.PathKey(f)) { present.append(f) } else { absent.append(f) }
        }
        return .files(names: mine, present: present, absent: absent)
    }

    // MARK: Per-session selection, batched (round 6d: delta review 8 F5)
    //
    // `selectSessionFiles` asked three questions per file, one hardened git each (a `log`, a `diff`, a `cat-file`; about
    // 16 ms of preparation per spawn, so seconds to minutes for a large chat). Each question is now asked of many files
    // at once, with exactly the per-file answer: a file the batched form cannot answer exactly goes through the per-file
    // form, which is kept (and is what the comparison test holds the batched forms to). Paths read from git are passed
    // back as literal pathspecs (`GitNameList.literal`): a file named `*` or `:(glob)…` is that file, where before it
    // attributed or shipped others (review 10 S3-2).

    /// Per file: the `Nucleic-Session` trailer values of the newest trunk commit that changed `path` (`log -1 <trunk> --
    /// <path>`, git's default history simplification), `[]` when there is none or git could not answer.
    ///
    /// Round 6h (6h-wiring-B, item 4): read with a 64 KiB limit (an honest answer is a few session ids, under 4 KiB), so
    /// a trailer block an agent inflated cannot cost the runner's 256 MiB default; past it the runner kills git and
    /// throws, which reads as "no owner" like any failure. That mapping is kept on purpose: every caller
    /// (`sessionFileOwners`, then `selectSessionFiles`, `sessionDiffStat`, `sessionDiff`) keeps a file only when its owners
    /// CONTAIN the chat, so "no owner" leaves the file out of the chat's promotion, badge and report (shipped by no chat,
    /// left on the trunk unshipped); it never lets a file be shipped, overwritten or landed that a known owner would stop.
    func sessionFileOwner(trunkBranch: String, path: String, in dir: String) async -> [String] {
        let owner = (try? await git.run(
            ["log", "-1", "--format=%(trailers:key=Nucleic-Session,valueonly,separator=%x2C)",
             "--end-of-options", trunkBranch, "--", path], in: dir, env: GitNameList.literal, outputLimit: 64 << 10))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Self.ownerList(owner)
    }

    private static func ownerList(_ text: String) -> [String] {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// ``sessionFileOwner(trunkBranch:path:in:)`` for many paths, keyed by their bytes. One `log --name-only -z` walk per
    /// argument batch over the commits ABOVE the newest merge on the trunk's first-parent chain (`rev-list
    /// --first-parent --min-parents=2 --max-count=1`): those commits form one line from the tip, each with one parent, so
    /// for every path the first of them that lists it is exactly the commit `log -1 -- <path>` shows (git's
    /// simplification only ever chooses at a merge, and the walk of a single line is in line order). A path no commit
    /// of that line changed, a walk that failed, a header that does not parse, or a name holding the header's `0x01`
    /// marker, goes through the per-file query.
    ///
    /// Round 6e (review B3, by experiment): the walk lists the FILES a commit changed, while `log -1 -- <p>` matches every
    /// path below `p` as well. When one chat replaced the file `a` by a folder holding `a/x` and another chat then edited
    /// `a/x`, the walk gave `a` to the first chat and the per-file query to the second, and the first chat's promotion
    /// (`checkout <trunk> -- a`, the whole folder) shipped the second chat's file. So every path where the two can differ
    /// is answered per file before the walk (``perFileOwnerPaths(trunkBranch:base:paths:in:)``): a path that is a folder
    /// prefix of another path of the set (by bytes, at a `/`), a path the trunk holds as a tree or a submodule entry, and a
    /// path whose type differs between `base` and the trunk (when `base` is given).
    func sessionFileOwners(
        trunkBranch: String, paths: [String], in dir: String, base: String? = nil
    ) async -> [HostPathBytes.PathKey: [String]] {
        var owners: [HostPathBytes.PathKey: [String]] = [:]
        let perFile = await perFileOwnerPaths(trunkBranch: trunkBranch, base: base, paths: paths, in: dir)
        var unresolved = Set(paths.map { HostPathBytes.PathKey($0) })
        for path in paths where perFile.contains(HostPathBytes.PathKey(path)) {
            owners[HostPathBytes.PathKey(path)] = await sessionFileOwner(trunkBranch: trunkBranch, path: path, in: dir)
            unresolved.remove(HostPathBytes.PathKey(path))
        }
        let walked = paths.filter { unresolved.contains(HostPathBytes.PathKey($0)) }
        guard !walked.isEmpty else { return owners }
        let boundary = (try? await git.run(
            ["rev-list", "--first-parent", "--min-parents=2", "--max-count=1", "--end-of-options", trunkBranch],
            in: dir))
        if let boundary, boundary.ok {
            let merge = boundary.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = merge.isEmpty ? [trunkBranch] : [trunkBranch, "^" + merge]
            let leading = ["-c", "core.quotePath=false", "log", "-z", "--name-only", "--no-renames",
                           "--format=%x01%H %P%x01%(trailers:key=Nucleic-Session,valueonly,separator=%x2C)%x01",
                           "--end-of-options"] + range + ["--"]
            for batch in Self.specBatches(walked) {
                // Round 6i (Z-(c) = C-3; X6h-3; H3-D178): the walk lists names and trailers of the trunk's own merges: 8 MiB
                // in total is the maximum read (past it the call is refused and the per-file reads below answer, as for
                // any failed batch); the runner's default would let an agent-made history cost 64 MiB.
                guard let walk = try? await git.runSpliced(
                          leading, batch, in: dir, env: GitNameList.literal, outputLimit: 8 << 20),
                      walk.ok
                else { continue }
                Self.readOwnerWalk(walk.stdout, into: &owners, unresolved: &unresolved)
            }
        }
        for path in paths where unresolved.contains(HostPathBytes.PathKey(path)) {
            let owner = await sessionFileOwner(trunkBranch: trunkBranch, path: path, in: dir)
            owners[HostPathBytes.PathKey(path)] = owner
        }
        return owners
    }

    /// Round 6e (review B3): the paths of `paths` whose owner the walk could answer differently from `log -1 -- <path>`,
    /// keyed by bytes: (1) a path that is a folder prefix of another path of the set (`q` starts with the bytes of `p`
    /// followed by `/`); (2) a path the trunk holds as a tree or a submodule entry (`ls-tree -t -z <trunk> -- <paths>`:
    /// without `-t` a tree whose path holds another requested path is descended into and not listed itself, V 2.47.3;
    /// literal pathspecs; a batch git does not answer sends all its paths per file); (3) with `base`, a path whose type
    /// changes between `base` and the trunk (`diff --raw -z`, status `T`; a batch git does not answer, likewise).
    func perFileOwnerPaths(
        trunkBranch: String, base: String?, paths: [String], in dir: String
    ) async -> Set<HostPathBytes.PathKey> {
        var perFile = Self.folderPrefixPaths(paths)
        for batch in Self.specBatches(paths) {
            guard let listed = try? await GitNameList.runRawSpliced(
                      git: git, ["-c", "core.quotePath=false", "ls-tree", "-t", "-z", "--end-of-options", trunkBranch, "--"],
                      batch, in: dir, env: GitNameList.literal),
                  listed.ok
            else {
                perFile.formUnion(batch.map { HostPathBytes.PathKey($0) })
                continue
            }
            for entry in HostPathBytes.splitAtNUL(listed.stdout) {
                // "<mode> <type> <id>\t<path>"
                guard let tab = entry.firstIndex(of: 0x09) else { continue }
                let fields = entry[entry.startIndex..<tab].split(separator: 0x20)
                guard fields.count == 3 else { continue }
                let type = Array(fields[1])
                if type == Array("tree".utf8) || type == Array("commit".utf8) {
                    perFile.insert(HostPathBytes.PathKey(bytes: Array(entry[(tab + 1)...])))
                }
            }
        }
        guard let base else { return perFile }
        for batch in Self.specBatches(paths) {
            guard let raw = try? await GitNameList.runRawSpliced(
                      git: git,
                      ["-c", "core.quotePath=false", "diff", "--raw", "-z", "--no-renames", "--end-of-options", base,
                       trunkBranch, "--"],
                      batch, in: dir, env: GitNameList.literal),
                  raw.ok
            else {
                perFile.formUnion(batch.map { HostPathBytes.PathKey($0) })
                continue
            }
            // ":<mode> <mode> <id> <id> <status>" then the path, each NUL-ended.
            let pieces = HostPathBytes.splitAtNUL(raw.stdout)
            var index = 0
            while index + 1 < pieces.count {
                let header = pieces[index]
                guard header.first == 0x3A else {
                    index += 1
                    continue
                }
                if header.last == 0x54 {  // `T`: a type change
                    perFile.insert(HostPathBytes.PathKey(bytes: pieces[index + 1]))
                }
                index += 2
            }
        }
        return perFile
    }

    /// The paths of `paths` that are a folder prefix of another one of them, by bytes (`a` of `a/x`; `a` is not one of
    /// `a-b` or `ab`). Case and Unicode spellings count as different names, as git keeps them.
    static func folderPrefixPaths(_ paths: [String]) -> Set<HostPathBytes.PathKey> {
        let sorted = Set(paths.map { Array($0.utf8) }).sorted { $0.lexicographicallyPrecedes($1) }
        var found = Set<HostPathBytes.PathKey>()
        for path in sorted where !path.isEmpty {
            let folder = path + [HostPathBytes.slash]
            // The first path not below `folder` in byte order: everything below it sorts right after `folder` itself.
            var low = 0
            var high = sorted.count
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle].lexicographicallyPrecedes(folder) { low = middle + 1 } else { high = middle }
            }
            if low < sorted.count, sorted[low].starts(with: folder) { found.insert(HostPathBytes.PathKey(bytes: path)) }
        }
        return found
    }

    /// Reads one owner walk (V, git 2.47.3: per commit a NUL-ended header piece `\x01<id> <parents>\x01<owners>\x01`,
    /// then its names, the first one after a `\n`, each NUL-ended). The first commit that lists a still unresolved path
    /// decides it. Stops reading (the rest stays unresolved, so per file) at anything it cannot read exactly: a header
    /// with more than one parent, an unparsable header, or a name holding `0x01`.
    static func readOwnerWalk(
        _ output: String, into owners: inout [HostPathBytes.PathKey: [String]],
        unresolved: inout Set<HostPathBytes.PathKey>
    ) {
        var current: [String]?
        var expectingFirstName = false
        for piece in HostPathBytes.splitAtNUL(output.utf8) {
            if piece.first == 0x01 {
                let fields = piece.split(separator: 0x01, omittingEmptySubsequences: false)
                guard fields.count == 4, fields[0].isEmpty, fields[3].isEmpty,
                      let ids = HostPathBytes.validUTF8(fields[1]),
                      let trailers = HostPathBytes.validUTF8(fields[2]),
                      ids.split(separator: " ").count <= 2
                else { return }
                current = ownerList(trailers)
                expectingFirstName = true
                continue
            }
            guard let commitOwners = current, !piece.contains(0x01) else { return }
            var name = piece[...]
            if expectingFirstName {
                guard name.first == 0x0A else { return }
                name = name.dropFirst()
                expectingFirstName = false
            }
            let key = HostPathBytes.PathKey(bytes: Array(name))
            if unresolved.remove(key) != nil { owners[key] = commitOwners }
        }
    }

    /// Per file: whether `diff --quiet <from> <to> -- <path>` exits non-zero (a difference, or git failed: counted as a
    /// divergence, as before).
    func divergedFile(from: String, to: String, path: String, in dir: String) async -> Bool {
        guard let d = try? await git.run(
            ["diff", "--quiet", "--end-of-options", from, to, "--", path], in: dir, env: GitNameList.literal)
        else { return false }
        return d.status != 0
    }

    /// ``divergedFile(from:to:path:in:)`` for many paths: one `diff --name-only -z --no-renames` per batch lists exactly
    /// the paths that differ between the two trees; a batch git did not answer goes per file.
    func divergedFiles(from: String, to: String, paths: [String], in dir: String) async -> Set<HostPathBytes.PathKey> {
        var diverged = Set<HostPathBytes.PathKey>()
        for batch in Self.specBatches(paths) {
            // Round 6e (review B4): bytes, keyed by bytes (no name is decoded or refused).
            if let listed = try? await GitNameList.runRawSpliced(
                   git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", from, to, "--"], batch,
                   in: dir, env: GitNameList.literal),
               listed.ok
            {
                diverged.formUnion(
                    HostPathBytes.splitAtNUL(listed.stdout).filter { !$0.isEmpty }.map { HostPathBytes.PathKey(bytes: $0) })
            } else {
                for path in batch {
                    if await divergedFile(from: from, to: to, path: path, in: dir) {
                        diverged.insert(HostPathBytes.PathKey(path))
                    }
                }
            }
        }
        return diverged
    }

    /// Per file: whether `cat-file -e <tree-ish>:<path>` succeeds (the object at that path exists here).
    func presentFile(in treeish: String, path: String, at dir: String) async -> Bool {
        (try? await git.run(["cat-file", "-e", "--end-of-options", "\(treeish):\(path)"], in: dir))?.ok == true
    }

    /// ``presentFile(in:path:at:)`` for many paths: those in the plain canonical form of ``batchesBlobLookup(_:)`` are read
    /// from one `ls-tree -t -z` per batch (listed is present; a submodule entry, whose commit is usually not in this
    /// repository's objects, goes per file, as does every other path and every path of a batch git did not answer).
    func presentFiles(in treeish: String, paths: [String], at dir: String) async -> Set<HostPathBytes.PathKey> {
        var present = Set<HostPathBytes.PathKey>()
        var single = paths.filter { !Self.batchesBlobLookup($0) }
        let batched = paths.filter { Self.batchesBlobLookup($0) }
        if !batched.isEmpty {
            if let out = try? await git.checkedSpliced(
                ["-c", "core.quotePath=false", "ls-tree", "-t", "-z", "--end-of-options", treeish], batched, in: dir)
            {
                var listed: [HostPathBytes.PathKey: String] = [:]
                for entry in HostPathBytes.splitAtNUL(out.utf8) {
                    // "<mode> <type> <sha>\t<path>"
                    guard let tab = entry.firstIndex(of: 0x09),
                          let meta = HostPathBytes.validUTF8(entry[entry.startIndex..<tab])
                    else { continue }
                    let fields = meta.split(separator: " ")
                    guard fields.count == 3 else { continue }
                    listed[HostPathBytes.PathKey(bytes: Array(entry[(tab + 1)...]))] = String(fields[1])
                }
                for path in batched {
                    switch listed[HostPathBytes.PathKey(path)] {
                    case nil: break
                    case "commit"?: single.append(path)
                    default: present.insert(HostPathBytes.PathKey(path))
                    }
                }
            } else {
                single += batched
            }
        }
        for path in single {
            if await presentFile(in: treeish, path: path, at: dir) { present.insert(HostPathBytes.PathKey(path)) }
        }
        return present
    }

    /// Stage `present`/`absent` at the trunk's content in `dir` (the transaction's private worktree)
    /// and commit them as the Managed Git identity, signed with the Managed Git key (it lands on a
    /// real branch); otherwise keep it explicitly unsigned (`.forceOff`), never the host's own
    /// signing key. See `trunkPromotionBody`. The worktree is discarded with the transaction, so a
    /// failure needs no reset.
    ///
    /// Round 6e (review B2): staged on a PRIVATE scratch index, never on the worktree's real index (which an agent can
    /// rewrite, or give a forged cache-tree, at any moment between the staging and `write-tree`): inside
    /// `HostGitStaging.withCheckedIndex` on the private worktree, the scratch index is `<copy>.only` (as `land`'s: an
    /// app-owned file in the copy's own folder, removed with the copy on every path), seeded with `read-tree <baseOID>`
    /// (the commit the promotion builds on, never the real index), then the checkout of `present` and the removal of
    /// `absent` on it, `write-tree` of it, and the commit of THAT tree (`expecting`: the transaction's record of the
    /// worktree's HEAD, review B1). The copy is then brought in line for exactly those paths (`reset -q <tree> -- …`, as
    /// `land` does), so the worktree's index, written back, matches the new HEAD.
    private func commitSessionFiles(
        present: [String], absent: [String], trunkBranch: String, session: SessionID,
        message: String, in dir: String, baseOID: String, expecting: HostGitPlumbingCommit.ExpectedHead
    ) async -> NvrPromoteResult {
        // No `--end-of-options`: `checkout` takes it only from git 2.44.0; `operand` refuses a leading `-`.
        guard let trunk = try? Self.operand(trunkBranch) else { return .failed("could not stage trunk content") }
        let (commitFlags, commitEnv, commitCleanup) =
            GitHubCredentialProvisioner.commitConfig(unsignedFallback: .forceOff)
        defer { commitCleanup() }
        let paragraphs = [message, Self.trailerParagraph([
            "Nucleic-Promote: 1", "Nucleic-Session: \(session.rawValue)", Self.coauthorTrailer])]
        let runner = self.git
        // The runner's inert probe, never a full runner: the probe runs under the repository's lock (S-B).
        let checkedTrust = HostGitTrust.current
        let checkedProbe = await runner.inertProbe(trust: checkedTrust)
        do {
            return try await HostGitStaging.withCheckedIndex(
                workTree: dir, trust: checkedTrust, dataRoot: NucleicPaths.dataRoot,
                probe: checkedProbe
            ) { (indexPath, beforeCommit) -> NvrPromoteResult in
                let scratch = ["GIT_INDEX_FILE": indexPath + ".only"]
                let literalScratch = GitNameList.literal.merging(scratch) { _, index in index }
                try await runner.checked(["read-tree", baseOID], in: dir, env: scratch)
                if !present.isEmpty {
                    // Spliced: `present` is this chat's whole unshipped file set. Each batch stages an
                    // independent subset of paths, so splitting only changes the process count.
                    // Literal pathspecs (round 6d, review 10 S3-2): `present` are names git listed; a file named `*`
                    // is that file.
                    let co = try await runner.runSpliced(["checkout", trunk, "--"], present, in: dir, env: literalScratch)
                    guard co.ok else {
                        return .failed(co.stderr.isEmpty ? "could not stage trunk content" : co.stderr)
                    }
                }
                // The deletions: each `absent` path leaves the scratch index and the private worktree, as an honest
                // `rm` did (finding MF3 of the fifth H3 delta review). Not `rm`: for a submodule entry it runs `git
                // status` inside the populated submodule with that submodule's own config (its filters would run on
                // this Mac). `update-index --force-remove` starts no git of its own and always stages the deletion;
                // its arguments after `--` are index paths, never options or patterns. A failure fails the promotion.
                for batch in Self.specBatches(absent) {
                    let removed = try await runner.runSpliced(
                        ["update-index", "--force-remove", "--"], batch, in: dir, env: scratch)
                    guard removed.ok else {
                        return .failed(removed.stderr.isEmpty ? "could not stage the deleted files" : removed.stderr)
                    }
                }
                for path in absent { Self.unlinkPromotionWorkTreeFile(path, in: dir) }
                let tree = try await runner.checked(["write-tree"], in: dir, env: scratch)
                guard !tree.isEmpty else { return .failed("could not stage trunk content") }
                // The copy (written back as the worktree's index) holds, for these paths, what the commit records.
                for batch in Self.specBatches(present + absent) {
                    try await runner.checkedSpliced(
                        ["reset", "-q", tree, "--"], batch, in: dir,
                        env: GitNameList.literal.merging(["GIT_INDEX_FILE": indexPath]) { _, index in index })
                }
                // The work tree must still be the one checked when the wrapper began (M3); otherwise no commit.
                try beforeCommit()
                // Nothing staged (base already matched the trunk for this chat's files) is `.unchanged`: no-op.
                switch await Self.promotionCommit(
                    git: runner, in: dir, baseOID: baseOID, expecting: expecting, tree: tree, paragraphs: paragraphs,
                    commitFlags: commitFlags, commitEnv: commitEnv)
                {
                case .success(.committed(let id)): return .promoted(sha: id)
                case .success(.unchanged): return .nothingToPromote
                case .failure(let why): return .failed(why.text)
                }
            }
        } catch {
            // A refused index or location, a staging step git refused, or a work tree changed before the commit:
            // nothing was committed (the private worktree is discarded with the transaction).
            return .failed(Self.describe(error))
        }
    }

    /// One `absent` file of a per-session promotion removed from the private worktree `dir`, relative to a descriptor of
    /// its folder (every folder opened `O_NOFOLLOW` from the worktree's link-free path): a link is removed as an entry,
    /// never followed, and a folder (a submodule's) is left. The worktree is discarded with the transaction, so a file
    /// left there changes nothing in the commit.
    private static func unlinkPromotionWorkTreeFile(_ path: String, in dir: String) {
        // Cut at the byte `/` (round 6d, review 10 S2-1: a `Character` cut kept `l/\u{301}x` as one name, which
        // `openat` would walk through a link `l`); every piece must be one plain component.
        let components = HostPathBytes.components(path, omittingEmpty: true)
        guard let name = components.last, components.allSatisfy({ HostPathBytes.isComponent($0) }),
              let walked = HostGitLocationResolver.linkFreePath(dir, trust: HostGitTrust.current),
              var folder = try? HostGitDescriptorFiles.openDirectory(walked, expected: nil)
        else { return }
        defer { HostGitDescriptorFiles.close(folder) }
        for component in components.dropLast() {
            guard let next = try? HostGitDescriptorFiles.openDirectory(named: component, in: folder) else { return }
            HostGitDescriptorFiles.close(folder)
            folder = next
        }
        #if os(Windows)
        let full = (walked as NSString).appendingPathComponent(path)
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: full, isDirectory: &isFolder), !isFolder.boolValue {
            try? FileManager.default.removeItem(atPath: full)
        }
        #else
        // Flags 0: never a folder; a link goes as the entry it is.
        _ = unlinkat(folder, name, 0)
        #endif
    }

    /// Why a promotion's commit was not made (its text is the promotion's `.failed`).
    private struct PromotionCommitFailure: Error, Sendable {
        let text: String
    }

    /// The promotion's own commit in its private worktree `dir` (round 6d: delta review 8 F3), by the app's one plumbing
    /// commit instead of a porcelain `commit`, which read `MERGE_HEAD`, `CHERRY_PICK_HEAD` and `MERGE_AUTOSTASH` from the
    /// worktree's admin directory `<C>/worktrees/<name>`, which an agent writes: the index the porcelain commit used (the
    /// worktree's own, which the squash's checked copy was written back into), `baseOID` as the parent and the swap's
    /// expected value (the worktree was made at it), signed exactly as the porcelain commit would have been (`.forceOff`:
    /// the managed key or unsigned). An unfinished operation there refuses (M17, "promote again"); its text is the
    /// promotion's `.failed`. In DEBUG, `testFailsPromotionCommit` fails it as a commit that exits 1 did.
    ///
    /// Round 6e: `tree` is the tree the caller wrote from an index only the app writes (the squash's checked copy, or the
    /// per-session scratch index: review B2), so no `write-tree` of the worktree's real index runs; `expecting` is the
    /// transaction's own record of the worktree's HEAD (`GitPromotionTransaction.expectedHead`: detached, or the
    /// promotion branch), checked once and swapped explicitly (review B1).
    private static func promotionCommit(
        git: GitRunner, in dir: String, baseOID: String, expecting: HostGitPlumbingCommit.ExpectedHead, tree: String,
        paragraphs: [String], commitFlags: [String], commitEnv: [String: String]
    ) async -> Result<HostGitPlumbingCommit.Outcome, PromotionCommitFailure> {
        #if DEBUG
        if testFailsPromotionCommit {
            return .failure(PromotionCommitFailure(text: injectedPromotionCommitFailure.stderr))
        }
        #endif
        do {
            return .success(try await HostGitPlumbingCommit.commit(
                git: git, workTree: dir, expecting: expecting, indexEnvironment: [:], tree: tree,
                paragraphs: paragraphs, commitFlags: commitFlags, commitEnvironment: commitEnv, occasion: .promote,
                head: baseOID))
        } catch {
            return .failure(PromotionCommitFailure(text: describe(error)))
        }
    }

    /// The trailers of an app commit as one message paragraph, passed as the commit's last `-m`
    /// (host-git plan, chain 9 and H3-D24). `--trailer` would make git run `interpret-trailers`
    /// with the repository's config, where `trailer.<alias>.cmd` names a command the agent can
    /// choose; a paragraph is message text and runs nothing. git joins `-m` paragraphs with one
    /// blank line, so the message ends in exactly the block `--trailer` appended to a message
    /// whose own last paragraph holds no trailers: `<message>\n\n<line>\n<line>…`. Each line is a
    /// whole `Key: value` trailer. A blank line would end the block early, so a blank line is
    /// dropped and a line break inside a line becomes a space (callers pass fixed keys and
    /// identifiers, so neither happens in practice).
    static func trailerParagraph(_ lines: [String]) -> String {
        lines
            .map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: "\n")
    }

    /// Promote a **single session's** landed work from the trunk into the real `base` branch, so a
    /// finished chat can ship without waiting for the rest of the project's chats to fall quiet
    /// (NVRSION §6 per-session promotion; the deferred autoship-on-completion, now implemented).
    ///
    /// Runs as a journaled transaction in a private worktree cut at `base`'s tip (see `promote`) plus
    /// the trunk *branch ref* — it **never touches the trunk working copy**, so every other session's
    /// locks, warm files, and re-ground state are left completely intact (the property the user relies on: siblings stay
    /// aware of each other's work, NVRSION §4, §7). The model is nvrsion-native: because the trunk
    /// is always conflict-free composed content (serialized per-file writes + re-ground, NVRSION
    /// §0.3), promoting a chat = lifting the **current trunk content of the files that chat is the
    /// latest author of** onto base — a direct content overwrite, never a 3-way replay, so it can't
    /// produce a merge conflict and is **idempotent** (a second promote finds the files already in
    /// base and ships nothing). See `selectSessionFiles` for the file selection and its one refusal.
    public func promoteSession(
        root: String, trunkPath: String, trunkBranch: String, base: String,
        session: SessionID, message: String
    ) async -> NvrPromoteResult {
        do {
            return try await promoteSessionJournaled(
                root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base,
                session: session, message: message)
        } catch {
            nvrsionLog.error("nvrsion promoteSession FAILED base=\(base, privacy: .public) why=\(Self.describe(error), privacy: .public)")
            return .failed(Self.describe(error))
        }
    }

    /// `promoteSession`, throwing only a simulated crash or an unexpected error (see `promoteJournaled`).
    func promoteSessionJournaled(
        root: String, trunkPath: String, trunkBranch: String, base: String,
        session: SessionID, message: String
    ) async throws -> NvrPromoteResult {
        trunkBranches[trunkPath] = trunkBranch  // round 6e: the app's record of the trunk's branch
        return try await withGate {
            // Read-only pre-check against the refs, in the root: nothing this chat could ship (or a
            // base divergence) needs no worktree and no journal record.
            let baseTip = (try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(base)"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !baseTip.isEmpty else { return .failed("base branch \(base) does not exist") }
            switch await selectSessionFiles(
                baseRev: baseTip, trunkBranch: trunkBranch, session: session, in: root) {
            case .nothing: return .nothingToPromote
            case .failed(let why): return .failed(why)
            case .conflicted(let files):
                nvrsionLog.error("nvrsion promoteSession CONFLICT session=\(session.rawValue, privacy: .public) files=\(files.joined(separator: ","), privacy: .public)")
                return .conflicted(files)
            case .files: break
            }
            let tx: GitPromotionTransaction
            do {
                tx = try await promotions.begin(promotionRequest(
                    .session, root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base))
            } catch let crash as GitOperationSimulatedCrash {
                throw crash
            } catch {
                return .failed(Self.describe(error))
            }
            return try await tx.run { (tx) async throws -> NvrPromoteResult in
                // Re-select against the captured base: the pre-check's tip may have moved.
                let dir = tx.workspacePath
                switch await self.selectSessionFiles(
                    baseRev: tx.baseOID, trunkBranch: trunkBranch, session: session, in: dir) {
                case .nothing: return .nothingToPromote
                case .failed(let why): return .failed(why)
                case .conflicted(let files):
                    nvrsionLog.error("nvrsion promoteSession CONFLICT session=\(session.rawValue, privacy: .public) files=\(files.joined(separator: ","), privacy: .public)")
                    return .conflicted(files)
                case .files(let names, let present, let absent):
                    let committed = await self.commitSessionFiles(
                        present: present, absent: absent, trunkBranch: trunkBranch,
                        session: session, message: message, in: dir, baseOID: tx.baseOID,
                        expecting: tx.expectedHead)
                    guard case .promoted(let head) = committed else { return committed }
                    try await tx.recordCommit(head)
                    do { try await tx.publish() } catch let crash as GitOperationSimulatedCrash {
                        throw crash
                    } catch {
                        nvrsionLog.error("nvrsion promoteSession NOT PUBLISHED base=\(base, privacy: .public) why=\(Self.describe(error), privacy: .public)")
                        return .failed(Self.describe(error))
                    }
                    // No trunk resync needed: idempotence comes from the content comparison above (a
                    // re-promote finds these files already in base), and the trunk is never touched —
                    // so this can't disturb any sibling session's in-flight work.
                    nvrsionLog.notice("nvrsion promoteSession session=\(session.rawValue, privacy: .public) base=\(base, privacy: .public) files=\(names.joined(separator: ","), privacy: .public) sha=\(head, privacy: .public)")
                    return .promoted(sha: head)
                }
            }
        }
    }

    /// As `promoteSession`, but instead of committing this session's files onto `base` (and
    /// advancing it), commits them onto a fresh `branchName` created at `base`'s current tip — for
    /// the PR ship path (`AppStore` pushes `branchName` and opens a PR with `base` as the target).
    /// `base` and the trunk are never touched; this can run alongside an in-flight whole-trunk or
    /// per-session promote without interference (its own private worktree, its own gate turn).
    ///
    /// File-selection and the base-divergence conflict guard are identical to `promoteSession` — see
    /// its doc comment for the full rationale. `branchName` is expected to be fresh (e.g.
    /// `nucleic/promote-<slug>`); an existing local branch of that name is reset to `base`'s tip so
    /// a retried promote reuses it rather than accumulating branches — but only when nothing is
    /// lost (D9): its tip must already be in `base`, reachable from another ref (a pushed PR
    /// branch), or consist only of earlier promotion output, and it is pinned under
    /// `refs/nucleic-recovery/` for the length of the operation. Otherwise the promotion refuses.
    public func promoteSessionToBranch(
        root: String, trunkPath: String, trunkBranch: String, base: String,
        session: SessionID, branchName: String, message: String
    ) async -> NvrPromoteToBranchResult {
        do {
            return try await promoteSessionToBranchJournaled(
                root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base,
                session: session, branchName: branchName, message: message)
        } catch {
            nvrsionLog.error("nvrsion promoteSessionToBranch FAILED base=\(base, privacy: .public) why=\(Self.describe(error), privacy: .public)")
            return .failed(Self.describe(error))
        }
    }

    /// `promoteSessionToBranch`, throwing only a simulated crash or an unexpected error.
    func promoteSessionToBranchJournaled(
        root: String, trunkPath: String, trunkBranch: String, base: String,
        session: SessionID, branchName: String, message: String
    ) async throws -> NvrPromoteToBranchResult {
        trunkBranches[trunkPath] = trunkBranch  // round 6e: the app's record of the trunk's branch
        return try await withGate {
            let baseTip = (try? await git.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(base)"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !baseTip.isEmpty else { return .failed("base branch \(base) does not exist") }
            switch await selectSessionFiles(
                baseRev: baseTip, trunkBranch: trunkBranch, session: session, in: root) {
            case .nothing: return .nothingToPromote
            case .failed(let why): return .failed(why)
            case .conflicted(let files):
                nvrsionLog.error("nvrsion promoteSessionToBranch CONFLICT session=\(session.rawValue, privacy: .public) files=\(files.joined(separator: ","), privacy: .public)")
                return .conflicted(files)
            case .files: break
            }
            let tx: GitPromotionTransaction
            do {
                tx = try await promotions.begin(promotionRequest(
                    .branch, root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base,
                    branchName: branchName))
            } catch let crash as GitOperationSimulatedCrash {
                throw crash
            } catch {
                return .failed(Self.describe(error))
            }
            return try await tx.run { (tx) async throws -> NvrPromoteToBranchResult in
                let dir = tx.workspacePath
                switch await self.selectSessionFiles(
                    baseRev: tx.baseOID, trunkBranch: trunkBranch, session: session, in: dir) {
                case .nothing: return .nothingToPromote
                case .failed(let why): return .failed(why)
                case .conflicted(let files):
                    nvrsionLog.error("nvrsion promoteSessionToBranch CONFLICT session=\(session.rawValue, privacy: .public) files=\(files.joined(separator: ","), privacy: .public)")
                    return .conflicted(files)
                case .files(let names, let present, let absent):
                    let committed = await self.commitSessionFiles(
                        present: present, absent: absent, trunkBranch: trunkBranch,
                        session: session, message: message, in: dir, baseOID: tx.baseOID,
                        expecting: tx.expectedHead)
                    switch committed {
                    case .promoted(let head):
                        try await tx.recordCommit(head)
                        nvrsionLog.notice("nvrsion promoteSessionToBranch session=\(session.rawValue, privacy: .public) branch=\(branchName, privacy: .public) files=\(names.joined(separator: ","), privacy: .public) sha=\(head, privacy: .public)")
                        return .promoted(branch: branchName, sha: head)
                    case .nothingToPromote: return .nothingToPromote
                    case .failed(let why): return .failed(why)
                    case .conflicted(let files): return .conflicted(files)
                    }
                }
            }
        }
    }

    // MARK: Integration status — does the trunk hold work to promote? (NVRSION §6)

    /// Whether the trunk carries work not yet in `base` — i.e. the explicit Integrate action would
    /// have something to promote. Mirrors `promote`'s fast-path gate (`git diff --quiet base trunk`,
    /// run in `root`): a non-zero exit means the trees differ, so there's work to integrate. Drives
    /// the sidebar's Integrate affordance — an up-arrow while there's work, a checkmark once the
    /// trunk is back in sync. Read-only (a ref-to-ref diff that never touches the index), so it
    /// needn't take the gate and can't stall a land. Best-effort: if the trunk branch doesn't exist
    /// yet — or git won't run — it reports `false` (nothing landed ⇒ nothing to integrate).
    public func hasPendingWork(root: String, trunkBranch: String, base: String) async -> Bool {
        guard let trunkBranch = try? Self.operand(trunkBranch), let base = try? Self.operand(base) else { return false }
        let exists = (try? await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(trunkBranch)^{commit}"], in: root))?.ok == true
        guard exists else { return false }
        guard let diff = try? await git.run(["diff", "--quiet", "--end-of-options", base, trunkBranch], in: root)
        else { return false }
        return diff.status != 0  // non-zero ⇒ trunk differs from base ⇒ there's work to integrate
    }

    // MARK: Per-session change count (NVRSION §6)

    /// The diffstat of a **single chat's** unshipped trunk work — the files this `session` is the
    /// latest author of (the identical selection `promoteSession` ships), measured `base`→trunk.
    /// Drives the sidebar's change-count badge for nvrsion sessions, which have no worktree to
    /// `WorktreeManaging.status` against (they share the trunk, NVRSION §2). Runs entirely against
    /// refs in the project `root` checkout — never the trunk working copy or index — so it's
    /// read-only and needn't take the gate; it can't stall a land. Returns `.empty` when the trunk
    /// branch doesn't exist yet, nothing is unshipped, or this chat owns none of the unshipped files.
    public func sessionDiffStat(
        root: String, trunkBranch: String, base: String, session: SessionID
    ) async -> DiffStat {
        guard let trunkBranch = try? Self.operand(trunkBranch), let base = try? Self.operand(base) else { return .empty }
        // No trunk branch yet (nothing has landed) ⇒ this chat has nothing to show.
        let exists = (try? await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(trunkBranch)^{commit}"], in: root))?.ok == true
        guard exists else { return .empty }

        // The unshipped files: where the trunk's tree differs from base. (`--no-renames` keeps a
        // rename as delete+add so per-file attribution stays simple, mirroring `promoteSession`.)
        // Round 6d (delta review 8 F8, review 10 S3-2): `-z`, cut at NUL bytes. Round 6e (review B4): read as bytes; only
        // an entry that is really not UTF-8 is left out (as `promoteSession` leaves it out), the rest is counted.
        let names = try? await GitNameList.runRaw(
            git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", base, trunkBranch], in: root)
        var unshipped: [String] = []
        if let names, names.ok {
            unshipped = GitNameList.listing(names.stdout).names
        }
        guard !unshipped.isEmpty else { return .empty }

        // Of those, the files this chat is the *latest* trunk author of — its files to ship. The same
        // attribution query `promoteSession` uses, so the badge previews exactly what would ship
        // (round 6d: batched, ``sessionFileOwners``; round 6e: with its per-file routing, review B3).
        let owners = await sessionFileOwners(trunkBranch: trunkBranch, paths: unshipped, in: root, base: base)
        let mine = unshipped.filter { owners[HostPathBytes.PathKey($0)]?.contains(session.rawValue) == true }
        guard !mine.isEmpty else { return .empty }

        // Added/removed line counts for exactly this chat's files, base→trunk (one numstat scoped to
        // `mine`). Each record is "added\tremoved\tpath"; a "-" count (binary file) reads as 0.
        // Spliced: `mine` is unbounded (every unshipped file this chat authored). A numstat is a
        // pathspec-filtered read, so the per-batch records concatenate into the same stream. `-z` and literal
        // pathspecs (round 6d).
        let numstat = (try? await git.runSpliced(
            ["diff", "--numstat", "-z", "--no-renames", "--end-of-options", base, trunkBranch, "--"], mine, in: root,
            env: GitNameList.literal))?.stdout ?? ""
        var added = 0, removed = 0
        for (_, counts) in (try? GitWorktreeManager.parseNumstatZ(numstat)) ?? [:] {
            added += counts.added
            removed += counts.removed
        }
        return DiffStat(filesChanged: mine.count, added: added, removed: removed)
    }

    /// The complete unshipped patch attributed to one chat. This is the full-fidelity analogue of
    /// ``sessionDiffStat`` used by an explicit diagnostic report: it applies the identical
    /// latest-author selection, but retains file records and patch text for the receiving agent.
    /// It reads refs only and never touches the shared trunk checkout or index.
    public func sessionDiff(
        root: String, trunkBranch: String, base: String, session: SessionID
    ) async throws -> Diff {
        let trunkBranch = try Self.operand(trunkBranch)
        let base = try Self.operand(base)
        let exists = try await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(trunkBranch)^{commit}"], in: root)
        guard exists.ok else { return Diff(stat: .empty, files: [], patch: "") }

        // Round 6d (delta review 8 F8, review 10 S3-2): `-z` lists cut at NUL bytes, names passed back as literal
        // pathspecs. Round 6e (review B4): read as bytes; an entry that is really not UTF-8 is left out (logged), as
        // `promoteSession` leaves it out, and a name holding U+FFFD is an ordinary name.
        let unshipped = try await GitNameList.names(
            git: git, ["diff", "--name-only", "-z", "--no-renames", "--end-of-options", base, trunkBranch], in: root)
        guard !unshipped.isEmpty else { return Diff(stat: .empty, files: [], patch: "") }

        // The same attribution as `promoteSession` (round 6d: batched, ``sessionFileOwners``; round 6e: with its per-file
        // routing, review B3). The per-file query this replaced threw on a failed `log`; a failed walk now falls back to
        // that query, which counts it as no owner.
        let owners = await sessionFileOwners(trunkBranch: trunkBranch, paths: unshipped, in: root, base: base)
        let mine = unshipped.filter { owners[HostPathBytes.PathKey($0)]?.contains(session.rawValue) == true }
        guard !mine.isEmpty else { return Diff(stat: .empty, files: [], patch: "") }

        // All three reads below are spliced: `mine` is unbounded, and each is a pathspec-filtered
        // diff whose per-batch output concatenates into the same stream (records for the first
        // two, a valid concatenated patch for the third). Not `checkedSpliced` for the `-z` lists: it trims blanks a
        // name may begin or end with.
        let numstatRun = try await git.runSpliced(
            ["diff", "--numstat", "-z", "--no-renames", "--end-of-options", base, trunkBranch, "--"], mine,
            in: root, env: GitNameList.literal)
        guard numstatRun.ok else {
            throw GitError.commandFailed(
                command: "git diff --numstat (\(mine.count) paths)", status: numstatRun.status,
                stderr: numstatRun.stderr)
        }
        let counts = try GitWorktreeManager.parseNumstatZ(numstatRun.stdout)
        let nameStatusRun = try await git.runSpliced(
            ["-c", "core.quotePath=false", "diff", "--name-status", "-z", "--no-renames",
             "--end-of-options", base, trunkBranch, "--"], mine,
            in: root, env: GitNameList.literal)
        guard nameStatusRun.ok else {
            throw GitError.commandFailed(
                command: "git diff --name-status (\(mine.count) paths)", status: nameStatusRun.status,
                stderr: nameStatusRun.stderr)
        }
        let files = try GitWorktreeManager.parseNameStatusZ(nameStatusRun.stdout).map { entry in
            let count = counts[HostPathBytes.PathKey(entry.path)] ?? (0, 0)
            return FileDiff(
                path: entry.path,
                oldPath: entry.oldPath,
                status: entry.status,
                added: count.added,
                removed: count.removed)
        }.sorted { $0.path < $1.path }
        // Round 6j (X6i-1): `outputLimit` is a total over every batch (see `runSpliced`): this is the diagnostic report's
        // whole patch, an honest large read (the runner's default is 64 MiB), so it keeps up to 256 MiB; past it the call
        // is refused (`outputTooLarge`), never cut.
        let patch = try await git.checkedSpliced(
            ["diff", "--no-renames", "--end-of-options", base, trunkBranch, "--"], mine,
            in: root, env: GitNameList.literal, outputLimit: 256 << 20)
        return Diff(
            stat: DiffStat(
                filesChanged: files.count,
                added: files.reduce(0) { $0 + $1.added },
                removed: files.reduce(0) { $0 + $1.removed }),
            files: files,
            patch: patch)
    }

    // MARK: Pre-land hook (NVRSION §5)

    /// How long a pre-land hook may run before it's killed and the edit rejected.
    public static let prelandTimeoutSeconds: TimeInterval = 10

    /// Round 6j (Z6i-2; H3-D197): how long the two output drains may keep reading after the hook exited or was terminated.
    /// A background program the hook started (a watcher, a dev server) can keep the pipes open for ever; the drains stop
    /// at this deadline so such a program cannot hold up the landing (it keeps running: stated limit L7-13).
    static let prelandDrainGraceSeconds: TimeInterval = 2

    /// Round 6k (RJ2-1; H3-D217): how long a hook gets to exit after SIGTERM before it is killed (SIGKILL), and again
    /// how long the kill gets to be reaped. A hook that ignores SIGTERM (`trap '' TERM`) is ended by the kill.
    static let prelandKillGraceSeconds: TimeInterval = 2

    /// The kill grace in force: ``prelandKillGraceSeconds``, or (tests only) the value a test sets.
    private static var effectivePrelandKillGrace: TimeInterval {
        #if DEBUG
        return testPrelandKillGrace ?? prelandKillGraceSeconds
        #else
        return prelandKillGraceSeconds
        #endif
    }

    /// The time limit in force: ``prelandTimeoutSeconds``, or (tests only) the value a test sets.
    private static var effectivePrelandTimeout: TimeInterval {
        #if DEBUG
        return testPrelandTimeout ?? prelandTimeoutSeconds
        #else
        return prelandTimeoutSeconds
        #endif
    }

    /// The drain grace in force: ``prelandDrainGraceSeconds``, or (tests only) the value a test sets.
    private static var effectivePrelandDrainGrace: TimeInterval {
        #if DEBUG
        return testPrelandDrainGrace ?? prelandDrainGraceSeconds
        #else
        return prelandDrainGraceSeconds
        #endif
    }

    /// Round 6j (Z6i-2): the flag the two drains of one pre-land hook share. `set()` is the deadline: each drain ends at
    /// its next poll.
    final class PrelandDrainStop: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// Round 6k (RJ2-1; H3-D217): the one place a pre-land hook's exit and a time limit meet. The hook's
    /// `terminationHandler` calls ``exited(_:)``; a caller awaits ``wait(upTo:)``, which answers the exit status at the
    /// exit or `nil` at the deadline, whichever comes first. There is no task group here (a task group waits for ALL its
    /// children, so a child that waits for the exit held the time-out back until the hook ended by itself: round 6j's
    /// race never fired). Every waiter is resumed exactly once: whoever removes it from `waiters` under the lock (the
    /// exit, or its own deadline timer) resumes it; the other finds it gone and does nothing. A waiter that comes after
    /// the exit is answered at once. The deadline timer is a plain `DispatchQueue` item (it holds no thread), and its
    /// delay is clamped so an absurd value (a test passing `greatestFiniteMagnitude`) waits for ever without overflowing
    /// the clock. A cancelled caller is not woken early: the hook ends at its exit or at its limit (at most the limit
    /// plus two grace periods), so nothing outlives the call.
    final class PrelandExitLatch: @unchecked Sendable {
        private struct Waiter {
            let id: UInt64
            let resume: (Int32?) -> Void
        }

        private let lock = NSLock()
        private var status: Int32?
        private var waiters: [Waiter] = []
        private var nextID: UInt64 = 0

        /// Whether the exit was seen (the process is reaped: its pid may be reused from here on, so no signal is sent).
        var hasExited: Bool {
            lock.lock()
            defer { lock.unlock() }
            return status != nil
        }

        /// The hook ended with `status`: every waiter is resumed with it, and later waiters are answered at once.
        func exited(_ newStatus: Int32) {
            lock.lock()
            if status == nil { status = newStatus }
            let answer = status
            let pending = waiters
            waiters = []
            lock.unlock()
            for waiter in pending { waiter.resume(answer) }
        }

        /// The exit status when the hook ends within `seconds` (at once when it already ended), else `nil`.
        func wait(upTo seconds: TimeInterval) async -> Int32? {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                lock.lock()
                if let ended = status {
                    lock.unlock()
                    continuation.resume(returning: ended)
                    return
                }
                let id = nextID
                nextID += 1
                waiters.append(Waiter(id: id, resume: { continuation.resume(returning: $0) }))
                lock.unlock()
                let milliseconds = Int(min(max(seconds, 0), 1_000_000) * 1000)
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [self] in
                    lock.lock()
                    guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                        lock.unlock()
                        return
                    }
                    let waiter = waiters.remove(at: index)
                    lock.unlock()
                    waiter.resume(nil)
                }
            }
        }
    }

    private enum HookOutcome: Sendable { case exited(Int32); case spawnFailed; case timedOut }

    #if !os(Windows)
    /// Round 6l (RK2-4; H3-D217): sends `signal` to the pre-land hook whose shell has pid `pid`, at the moment of the call
    /// (the caller has checked that the exit was not seen). When `getpgid(pid) == pid` (the hook leads its own process
    /// group: measured on macOS for a Foundation `Process`) it goes to the group, `kill(-pid, signal)`; when the call
    /// fails or the group is not the hook's own, to the pid alone (round 6k's behaviour). Never a pid of 0 or 1 (`-0`
    /// and `-1` would signal the app's own group and every process), and never the app's own group
    /// (`getpgid(pid) != getpgrp()`). A normal exit signals nothing: the callers reach this only after a time-out.
    static func signalHook(pid: pid_t, _ signal: Int32) {
        guard pid > 1 else { return }
        let group = getpgid(pid)
        if group == pid, group != getpgrp() {
            _ = kill(-pid, signal)
        } else {
            _ = kill(pid, signal)
        }
    }
    #endif

    /// Run `command` via `/bin/sh -c` on the host in the trunk dir, with the edited paths in
    /// `NUCLEIC_NVR_PATHS`. Returns whether it passed (exit 0 within the timeout) and its combined
    /// output (stderr+stdout) to feed back. A timeout or spawn failure counts as a failure.
    ///
    /// Round 6k (RJ2-1; H3-D217): at the time limit the hook is sent SIGTERM; one that is still running
    /// ``prelandKillGraceSeconds`` later is sent SIGKILL (its exit is then awaited for the same grace), and only then do
    /// the drains get their own grace. Round 6l (RK2-4; measured: Foundation's `Process` makes the hook the leader of its
    /// own process group on macOS, group id = pid): both signals go to the hook's whole group when it leads one
    /// (``signalHook(pid:_:)``), so a program the shell runs without `exec` (`sh -c 'make; sleep 100'`) ends with it;
    /// when it does not (or the group cannot be read), only the shell's pid is signalled, as in round 6k. Stated limit
    /// L8-4, as it now stands: a program that left the hook's process group (`setsid`, a daemon) can keep running, and
    /// can still write into the trunk, after the landing is rejected.
    ///
    /// **Unsupported on Windows** (docs/WINDOWS_PORT.md §9.5): hook commands are `sh` one-liners,
    /// and there is no `sh` there — `cmd.exe` would run them with different semantics, silently, at
    /// the exact moment the hook is supposed to be a safety gate. So a configured hook rejects the
    /// land with a message that says why, rather than failing as an opaque spawn error (which is
    /// what the POSIX path would have reported, and reads like the hook itself failed). Revisit
    /// when `hydrashell` ports to Windows and can run these.
    private func runPrelandHook(
        _ command: String, trunkPath: String, paths: [String]
    ) async -> (passed: Bool, output: String) {
        #if os(Windows)
        return (
            false,
            "pre-land hooks are not supported on Windows yet: the hook is an `sh` command and "
                + "Windows has no `sh` to run it with. Remove the hook from this trunk's settings "
                + "to land here, or land from a macOS/Linux host."
        )
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: trunkPath)
        var env = ProcessInfo.processInfo.environment
        env["NUCLEIC_NVR_PATHS"] = paths.joined(separator: " ")
        // Pin any git (every remote) the hook runs to the Managed Git key (never the user's
        // ssh-agent/personal keys). GIT_SSH_COMMAND governs only git, so a standalone `ssh` is
        // unaffected. No-op when unset. Shredded after the hook exits (the func awaits it).
        let (gitEnv, gitCleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { gitCleanup() }
        for (k, v) in gitEnv where k != "GH_CONFIG_DIR" { env[k] = v }
        process.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        // Round 6i (X-§7a; H3-D178): each stream keeps at most `prelandOutputLimit` (1 MiB); the rest is read and thrown
        // away, so a hook that prints a flood (or one an agent edited) neither fills this process's memory nor blocks
        // on a full pipe, and the outcome text below is built from what was kept.
        // Round 6j (Z6i-2; H3-D197): both drains share one `stop` (the deadline, set below), and each polls its descriptor,
        // so a program that keeps a pipe open after the hook ended cannot hold this function (and the landing) up.
        let stop = PrelandDrainStop()
        let timeoutSeconds = Self.effectivePrelandTimeout
        let graceSeconds = Self.effectivePrelandDrainGrace
        let killGraceSeconds = Self.effectivePrelandKillGrace
        async let outData = Self.readToEnd(outPipe.fileHandleForReading, keeping: Self.prelandOutputLimit, stop: stop)
        async let errData = Self.readToEnd(errPipe.fileHandleForReading, keeping: Self.prelandOutputLimit, stop: stop)

        // Round 6k (RJ2-1; H3-D217): the hook's exit and its time limit are raced by `PrelandExitLatch`, never by a task
        // group (a group waits for all its children, so the limit was seen only after the hook ended by itself). The
        // handler is set *before* run, GitRunner-style, so a fast exit isn't missed.
        let latch = PrelandExitLatch()
        process.terminationHandler = { latch.exited($0.terminationStatus) }
        var spawned = true
        do {
            #if os(Linux)
            // An empty mask for the hook: with this pool thread's SIGTERM blocked, the
            // timeout's SIGTERM (`signalHook`) would never reach it.
            try SpawnSignalMask.withEmptyMaskForSpawn { try process.run() }
            #else
            try process.run()
            #endif
        } catch {
            process.terminationHandler = nil
            spawned = false
        }
        let outcome: HookOutcome
        if !spawned {
            outcome = .spawnFailed
        } else if let status = await latch.wait(upTo: timeoutSeconds) {
            outcome = .exited(status)
        } else {
            // The limit came first: SIGTERM while the hook runs; if it ignores that (or is stuck), SIGKILL after the
            // kill grace; then the drains' grace below. Nothing is signalled once the exit was seen (the pid is free).
            // Round 6l (RK2-4): when the hook leads its own process group (Foundation's `Process` makes it so on macOS:
            // its group id is its pid), the signals go to the whole GROUP (`signalHook`), so a program the shell runs
            // without `exec` goes with it; otherwise to the shell's pid only, as in round 6k. The remaining limit L8-4:
            // a program that left the hook's group (`setsid`, a daemon) can outlive the time-out.
            outcome = .timedOut
            if !latch.hasExited, process.isRunning { Self.signalHook(pid: process.processIdentifier, SIGTERM) }
            if await latch.wait(upTo: killGraceSeconds) == nil, !latch.hasExited, process.isRunning {
                Self.signalHook(pid: process.processIdentifier, SIGKILL)
                _ = await latch.wait(upTo: killGraceSeconds)
            }
        }
        // Round 6j (Z6i-2; H3-D197): the hook is terminated BEFORE the drains are awaited (they used to be awaited first,
        // so the limit never took effect), and the drains stop `prelandDrainGraceSeconds` after the hook exited or was
        // terminated (or at once when it never started).
        let deadline = Task {
            if case .spawnFailed = outcome { stop.set(); return }
            try? await Task.sleep(for: .seconds(graceSeconds))
            stop.set()
        }
        let out = (String(decoding: await errData, as: UTF8.self)
            + String(decoding: await outData, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        deadline.cancel()
        switch outcome {
        case .timedOut:
            return (false, "pre-land hook timed out after \(Int(timeoutSeconds))s"
                + (out.isEmpty ? "" : "\n\(out)"))
        case .spawnFailed:
            return (false, "could not start pre-land hook")
        case .exited(let status):
            return (status == 0, out)
        }
        #endif
    }

    /// Round 6i (X-§7a): how much of each of a pre-land hook's two streams is kept (1 MiB); internal for the test.
    static let prelandOutputLimit = 1 << 20

    /// Round 6i (X-§7a): reads `handle` to its end on a global queue and returns its FIRST `limit` bytes; whatever comes
    /// after is read in 64 KiB pieces and discarded (the writer is never left blocked on a full pipe, and nothing past
    /// the limit is held). A read that throws ends the drain with what was kept, as the unbounded `readToEnd` did.
    private static func readToEnd(_ handle: FileHandle, keeping limit: Int, stop: PrelandDrainStop) async -> Data {
        await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: readBounded(handle, keeping: limit, stop: stop)) }
        }
    }

    /// The synchronous body of ``readToEnd(_:keeping:stop:)`` (internal so a test can drive it with a pipe it fills).
    /// Round 6j (Z6i-2; H3-D197): the descriptor is polled (100 ms), never read blocking, and the drain ends at the end
    /// of the stream or, when `stop` is set, at its next turn; so the descriptor is in use only until this function
    /// returns, and the caller (which awaits it) closes the `Pipe` afterwards. Windows: the hook is refused there, the
    /// blocking loop is kept as it was.
    static func readBounded(_ handle: FileHandle, keeping limit: Int, stop: PrelandDrainStop = PrelandDrainStop()) -> Data {
        var kept = Data()
        let wanted = max(0, limit)
        #if os(Windows)
        while true {
            guard let piece = try? handle.read(upToCount: 64 * 1024), !piece.isEmpty else { break }
            if kept.count < wanted { kept.append(piece.prefix(wanted - kept.count)) }
        }
        #else
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !stop.isSet {
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&request, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                if kept.count < wanted { kept.append(contentsOf: buffer[0..<min(count, wanted - kept.count)]) }
                continue
            }
            if count == 0 { break }
            if errno == EINTR || errno == EAGAIN { continue }
            break
        }
        #endif
        return kept
    }

    // MARK: Helpers

    private func recordObserved(session: SessionID, trunkPath: String, paths: [String]) async {
        let found = await blobShas(trunkPath: trunkPath, paths: paths)
        for (p, answer) in zip(paths, found) {
            // A lookup that couldn't run records nothing: the stale entry then reads as "moved" at
            // the next grant (the agent re-reads), whereas recording "" would assert the file is
            // absent from the trunk and hide a real change.
            guard let sha = answer else { continue }
            observed[session, default: [:]][p] = sha
        }
    }

    /// ``blobSha(trunkPath:path:)`` for many paths at once, in the order of `paths`: the sha (`""` when absent), or nil
    /// when it could not be looked up. A path in plain canonical form (``batchesBlobLookup(_:)``) is read with the other
    /// such paths from one `ls-tree -z HEAD -- <paths>` per argument batch (as `GitWorktreeManager.blobSHAs` reads a lock
    /// set), mapped back by exact byte equality, absent ⇒ `""`; every other path, and every path of a batch git did not
    /// answer, goes through the per-path call unchanged. Paths are told apart by their bytes, never by `String`'s canonical
    /// equivalence (git answers two Unicode spellings differently). So the answers are the per-path call's, without one git
    /// per path (a landing of thousands of paths spawned one hardened git each: integration round 4a, performance).
    func blobShas(trunkPath: String, paths: [String]) async -> [String?] {
        var answers: [[UInt8]: String] = [:]
        var seen = Set<[UInt8]>()
        var batched: [String] = []
        var single: [String] = []
        for path in paths where seen.insert(Array(path.utf8)).inserted {
            if Self.batchesBlobLookup(path) { batched.append(path) } else { single.append(path) }
        }
        if !batched.isEmpty {
            do {
                // `ls-tree` takes its paths without wildcards; after `--end-of-options` they follow the tree directly. `-t`:
                // a folder asked for beside a path inside it is still listed (without it `ls-tree` only recurses into it),
                // as `rev-parse HEAD:<folder>` answers its tree.
                let out = try await git.checkedSpliced(
                    ["-c", "core.quotePath=false", "ls-tree", "-t", "-z", "--end-of-options", "HEAD"], batched,
                    in: trunkPath)
                var listed: [[UInt8]: String] = [:]
                // Cut at NUL bytes and at the first tab byte (round 6d, review 10 S2-10).
                for entry in HostPathBytes.splitAtNUL(out.utf8) {
                    // "<mode> <type> <sha>\t<path>"
                    guard let tab = entry.firstIndex(of: 0x09),
                          let meta = HostPathBytes.validUTF8(entry[entry.startIndex..<tab])
                    else { continue }
                    let fields = meta.split(separator: " ")
                    guard fields.count == 3 else { continue }
                    listed[Array(entry[(tab + 1)...])] = String(fields[2])
                }
                for path in batched { answers[Array(path.utf8)] = listed[Array(path.utf8)] ?? "" }
            } catch {
                nvrsionLog.error("nvrsion blob sha batch failed paths=\(batched.count, privacy: .public) error=\(String(describing: error), privacy: .public); per path")
                single += batched
            }
        }
        for path in single {
            if let sha = await blobSha(trunkPath: trunkPath, path: path) { answers[Array(path.utf8)] = sha }
        }
        return paths.map { answers[Array($0.utf8)] }
    }

    /// Whether `path` is in the plain canonical form the batched lookup answers exactly as `rev-parse HEAD:<path>` does:
    /// printable ASCII only (no NUL, newline or tab; non-ASCII names are left to the per-path call, which git's Unicode
    /// precomposition may spell differently from the tree's bytes), not beginning with `:`, no leading or trailing `/`, no
    /// doubled `/`, and no empty, `.` or `..` component.
    static func batchesBlobLookup(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix(":"), !path.hasPrefix("/"), !path.hasSuffix("/") else { return false }
        guard path.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// The trunk's current blob sha for `path` (`""` if absent — deleted/untracked), or `nil` when
    /// git could not be run at all (a spawn failure such as descriptor exhaustion). Those are
    /// different answers: absence is a fact about the trunk, a failed lookup is not.
    func blobSha(trunkPath: String, path: String) async -> String? {
        let res: GitCommandResult
        do {
            res = try await git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", "HEAD:\(path)"], in: trunkPath)
        } catch {
            nvrsionLog.error("nvrsion blob sha lookup failed path=\(path, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return nil
        }
        guard res.ok else { return "" }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if DEBUG
extension NvrsionTrunk {
    /// Tests only: when true, the promotion's own commit (in its private worktree, whole-trunk or
    /// per-session) fails as a git commit that exits 1 would, after the squash merge and before
    /// anything else is advanced. git is not run for it.
    @TaskLocal static var testFailsPromotionCommit: Bool = false

    /// Round 6j (Z6i-2; H3-D197), tests only: the pre-land hook's time limit, in seconds, in place of
    /// ``prelandTimeoutSeconds`` (what `prelandTimeoutSeconds` is read for in `runPrelandHook`).
    @TaskLocal static var testPrelandTimeout: TimeInterval?

    /// Round 6j (Z6i-2), tests only: the drain grace, in seconds, in place of ``prelandDrainGraceSeconds``. A test that
    /// proves the hook is terminated BEFORE the drains are awaited sets it far above the test's time limit.
    @TaskLocal static var testPrelandDrainGrace: TimeInterval?

    /// Round 6k (RJ2-1; H3-D217), tests only: the kill grace, in seconds, in place of ``prelandKillGraceSeconds``.
    @TaskLocal static var testPrelandKillGrace: TimeInterval?

    /// Round 6j (Z6i-7), tests only: called with the trunk's path in `resyncTrunk` after its first look at the trunk
    /// (the one that finds it settled) and before the look that precedes the merge: the place where an agent can start a
    /// merge of its own in between.
    @TaskLocal static var testAfterResyncLook: (@Sendable (String) -> Void)?

    /// What the runner returns for a `git commit` that exits 1.
    static let injectedPromotionCommitFailure = GitCommandResult(
        status: 1, stdout: "", stderr: "injected promotion commit failure")
}
#endif
