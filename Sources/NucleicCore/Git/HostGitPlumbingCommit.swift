import Foundation
import HydrangeaCore

// os.Logger on Darwin; HydrangeaCore's PortableLogging.swift shim elsewhere.
#if canImport(os)
import os
#endif

/// The app's one way to commit (host-git plan, section 3.14; round 6d: delta review 8 F2, F3 and (C), honest-use review
/// H1-4 and section 7 rule 4; round 6e: review B1, B2, B15). A porcelain `git commit` reads state an agent can plant in
/// the git directory of a chat's worktree or of the trunk: a `MERGE_HEAD` adds a parent (or becomes the only one, when it
/// descends from HEAD), a `CHERRY_PICK_HEAD` gives the commit another commit's author and date under the user's
/// signature, and a `MERGE_AUTOSTASH` is applied afterwards. Every commit the app makes is therefore built from plumbing:
///
/// 1. the git directory is looked at by descriptor (``operationMarkers(workTree:)``); a merge, cherry-pick, revert or
///    rebase in progress refuses with `HostGitRefusal.operationInProgress` and the M17 notice (the chat's changes stay
///    in its worktree, uncommitted). The runner refuses an autostash separately (its own gate);
/// 2. round 6e (review B1): the symbolic HEAD is read ONCE and must name exactly the branch the caller expects
///    (``ExpectedHead``, from the app's own records: the chat's branch, the ship target, the trunk's branch, the
///    promotion's branch), or be detached where the caller works on a detached HEAD; otherwise
///    ``HostGitUnexpectedHead`` (and the M17 notice with the verb `branch`): `HEAD` is a file the agent can re-point, and
///    a swap through it moved whatever branch it named;
/// 3. the parent is resolved once from that branch's own ref (or given by the caller: the commit the branch named when
///    the operation began);
/// 4. `write-tree` of exactly the index the caller commits (the checked copy where the caller has one), or the tree the
///    caller already wrote from an index only the app writes (round 6e, review B2: the squash and the promotions write it
///    inside the checked-index wrapper or on a private scratch index);
/// 5. a tree equal to the parent's is "nothing to commit" (`.unchanged`), the outcome each caller already handles;
/// 6. `commit-tree <tree> -p <parent>` with the message git's `whitespace` clean-up would store for `-m`
///    (``committedMessage(_:)``; an empty message refuses: review B15), signed exactly when a porcelain commit under the
///    same profile and flags would have been (``signingArguments(git:commitFlags:commitEnvironment:workTree:)``), with the
///    caller's flags and environment (identity);
/// 7. `update-ref --no-deref -m "commit: <subject>" refs/heads/<branch> <new> <parent>`: a compare-and-swap of the
///    EXPECTED branch from the parent of step 3 (`commit (initial): <subject>` and an old value that must not exist on an
///    unborn branch), never of `HEAD` (git still writes HEAD's reflog line when HEAD names that branch, V 2.47.3). Round
///    6f (RB-1): `--no-deref` stands right after the verb, so a symbolic ref an agent planted at that branch's name is
///    replaced, never followed to move the branch it names (`advanceHead`). A site that works on a detached HEAD swaps
///    `--no-deref HEAD`, which never moves a branch, whatever HEAD names by then.
///
/// `commit-tree` and `update-ref` read none of the state files, so a file planted after the look changes nothing in the
/// commit, and a HEAD re-pointed after step 2 changes only which branch's reflog gets HEAD's line, never which branch
/// moves. What porcelain wrote and this does not: `COMMIT_EDITMSG` (git's own copy of the last message), the removal of
/// `MERGE_HEAD`/`MERGE_MSG`/`SQUASH_MSG`/`AUTO_MERGE`/`REVERT_HEAD` (a refusal now stops before any of them could
/// matter), the stat refresh of the index (`write-tree` still records the cache-tree), rerere's post-commit step and
/// auto-maintenance (pinned off anyway). Nothing in the app reads `COMMIT_EDITMSG` or `ORIG_HEAD` (porcelain `commit`
/// writes no `ORIG_HEAD` either).
enum HostGitPlumbingCommit {
    /// What ``commit(git:workTree:expecting:indexEnvironment:tree:paragraphs:commitFlags:commitEnvironment:occasion:head:)``
    /// did.
    enum Outcome: Sendable, Equatable {
        /// The expected branch (or the detached HEAD) now names this new commit.
        case committed(String)
        /// The index's tree is the parent's own (on an unborn branch: the index holds nothing): nothing was committed.
        case unchanged
    }

    /// Round 6e (review B1): the ref a commit may move, as the app's own records name it; never read from `HEAD`.
    enum ExpectedHead: Sendable, Equatable {
        /// HEAD must name `refs/heads/<name>`; that ref is swapped. `name` is the short branch name.
        case branch(String)
        /// HEAD must be detached (the promotions' private worktrees cut with `--detach`); `--no-deref HEAD` is swapped.
        case detached

        /// `refs/heads/<name>`, or nil when detached.
        var refName: String? {
            if case .branch(let name) = self { return "refs/heads/" + name }
            return nil
        }
    }

    /// What an unfinished operation leaves in a git directory, looked at by existence only.
    struct OperationMarkers: Sendable, Equatable {
        var mergeHead = false
        var cherryPickHead = false
        var revertHead = false
        var rebaseMerge = false
        var rebaseApply = false
        var sequencer = false

        /// The operation a commit refuses for, or nil when the git directory shows none. A `sequencer` folder alone (a
        /// multi-commit cherry-pick or revert between two of its picks) is reported as a cherry-pick: `git cherry-pick
        /// --continue` and `--abort` serve a revert sequence as well.
        var pending: HostGitPendingOperation? {
            if mergeHead { return .merge }
            if rebaseMerge || rebaseApply { return .rebase }
            if cherryPickHead { return .cherryPick }
            if revertHead { return .revert }
            if sequencer { return .cherryPick }
            return nil
        }
    }

    /// The step-1 look: the git directory of the checkout at `workTree`, as the location rule resolves it, opened by
    /// descriptor with the identity the rule records, and each marker looked at with `fstatat(AT_SYMLINK_NOFOLLOW)`
    /// relative to it (nothing is read or followed). Nil when the location does not resolve or the folder cannot be
    /// opened as the one the rule saw (the runner would refuse such a location as well).
    static func operationMarkers(workTree: String) -> (markers: OperationMarkers, location: HostGitLocation)? {
        guard let found = lookInGitDirectory(workTree: workTree, names: [
            "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer",
        ]) else { return nil }
        let exists = found.exists
        let markers = OperationMarkers(
            mergeHead: exists[0], cherryPickHead: exists[1], revertHead: exists[2], rebaseMerge: exists[3],
            rebaseApply: exists[4], sequencer: exists[5])
        return (markers, found.location)
    }

    /// Whether each of `names` exists in the git directory of the checkout at `workTree` (see ``operationMarkers``).
    private static func lookInGitDirectory(
        workTree: String, names: [String]
    ) -> (exists: [Bool], location: HostGitLocation)? {
        guard case .success(.some(let location)) = HostGitLocationResolver.resolve(
                  cwd: workTree, args: ["commit"], callerEnvironment: [:], trust: HostGitTrust.current),
              let identity = HostGitLocationResolver.identity(of: location),
              let expected = location.isLinkedWorktree ? identity.admin : identity.common
        else { return nil }
        let directory: Int32
        do {
            directory = try HostGitDescriptorFiles.openDirectory(location.gitDirectory, expected: expected)
        } catch {
            return nil
        }
        defer { HostGitDescriptorFiles.close(directory) }
        func exists(_ name: String) -> Bool {
            #if os(Windows)
            return (try? FileManager.default.attributesOfItem(atPath: location.gitDirectory + "/" + name)) != nil
            #else
            var info = stat()
            return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            #endif
        }
        return (names.map(exists), location)
    }

    /// Steps 1 to 7 (see the type's comment). `workTree` is the checkout's top (git runs there); `expecting` the branch
    /// (or detached HEAD) the caller's own records say the checkout is on; `indexEnvironment` names the index
    /// `write-tree` reads (`["GIT_INDEX_FILE": <copy>]` for a checked copy, `[:]` for the real index); `tree`, when
    /// given, is a tree the caller already wrote from an index only the app writes (then no `write-tree` runs here);
    /// `paragraphs` are what the porcelain call passed as its `-m` arguments, in order; `commitFlags` and
    /// `commitEnvironment` are `GitHubCredentialProvisioner.commitConfig`'s (identity and the managed key). `head`, when
    /// given, is the commit the expected branch named when the caller's operation began (the parent and the swap's
    /// expected value); otherwise it is read here from that branch's ref, once.
    ///
    /// Throws (see ``isRefusal(_:)``) `HostGitRefusal.operationInProgress(_, occasion:, …)` (after posting M17) for an
    /// unfinished operation and ``HostGitUnexpectedHead`` (after posting M17 with the verb `branch`) for a HEAD that is
    /// not the expected one; `GitError.commandFailed` for an empty message, a git directory that cannot be inspected, a
    /// failed step, or a branch that moved before the swap (the caller's commit failure path; nothing is retried here),
    /// and whatever the runner throws.
    static func commit(
        git: GitRunner, workTree: String, expecting: ExpectedHead, indexEnvironment: [String: String],
        tree givenTree: String? = nil, paragraphs: [String], commitFlags: [String],
        commitEnvironment: [String: String], occasion: HostGitCommitOccasion, head given: String? = nil
    ) async throws -> Outcome {
        // Review B15: `commit-tree -m ""` reads the message from its standard input; an app commit always has one.
        let message = committedMessage(paragraphs)
        guard !message.isEmpty else {
            throw GitError.commandFailed(
                command: "git commit-tree", status: 1, stderr: "Nucleic made no commit: the commit message is empty.")
        }
        let location = try refuseUnfinishedOperation(workTree: workTree, occasion: occasion)
        try await requireExpectedHead(git: git, workTree: workTree, expecting: expecting, occasion: occasion,
                                      location: location)
        let head: String?
        if let given {
            head = given
        } else {
            head = try await readExpectedHead(git: git, workTree: workTree, expecting: expecting)
        }
        let tree: String
        if let givenTree {
            tree = givenTree
        } else {
            tree = try await git.checked(["write-tree"], in: workTree, env: indexEnvironment)
        }
        guard !tree.isEmpty else {
            throw GitError.commandFailed(command: "git write-tree", status: 0, stderr: "no tree written")
        }
        if let head {
            let headTree = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "\(head)^{tree}"], in: workTree)
            if tree == headTree { return .unchanged }
        } else {
            // An unborn branch: what `diff --cached --quiet` answered before (0: the index holds nothing to commit).
            let staged = try await git.run(["diff", "--cached", "--quiet"], in: workTree, env: indexEnvironment)
            if staged.status == 0 { return .unchanged }
        }
        let id = try await writeCommitObject(
            git: git, workTree: workTree, tree: tree, parent: head, message: message,
            commitFlags: commitFlags, commitEnvironment: commitEnvironment)
        #if DEBUG
        // Tests only (review B1): between the one read of the symbolic HEAD and the swap.
        if let hook = testBeforeSwap { await hook(workTree) }
        #endif
        do {
            try await advanceHead(
                git: git, workTree: workTree, swapping: expecting, to: id, from: head,
                reflog: reflogMessage(message, initial: head == nil))
        } catch let moved as HeadMoved {
            throw GitError.commandFailed(
                command: "git update-ref " + (expecting.refName ?? "HEAD"), status: moved.status, stderr: moved.stderr)
        }
        return .committed(id)
    }

    /// Item 6 of round 6e (review B6): whether `error`, thrown by ``commit`` (or by `GitWorktreeManager.finalize`, which
    /// commits through it), is a REFUSAL the user must be told about (an unfinished operation, or a HEAD that is not on
    /// the expected branch: the chat's changes stay uncommitted in its worktree), as opposed to a failure. "Nothing to
    /// commit" is never thrown: it is ``Outcome/unchanged`` (`finalize` then returns normally).
    static func isRefusal(_ error: Error) -> Bool {
        if error is HostGitUnexpectedHead { return true }
        if let refusal = error as? HostGitRefusal, case .operationInProgress = refusal { return true }
        return false
    }

    /// Step 1 alone: throws (and posts M17) when the checkout at `workTree` is in the middle of a merge, cherry-pick,
    /// revert or rebase, and `GitError.commandFailed` when its git directory cannot be inspected. Returns the location
    /// the look resolved.
    @discardableResult
    static func refuseUnfinishedOperation(
        workTree: String, occasion: HostGitCommitOccasion
    ) throws -> HostGitLocation {
        guard let found = operationMarkers(workTree: workTree) else {
            throw GitError.commandFailed(
                command: "git commit", status: 128, stderr: "fatal: cannot inspect the git directory.\n")
        }
        let location = found.location
        guard let operation = found.markers.pending else { return location }
        HostGitNotices.post(HostGitNotice(
            kind: .operationInProgress, commonDirectory: location.commonDirectory, workTree: workTree,
            redactedKeys: [], verb: operation.rawValue, detail: occasion.rawValue))
        throw HostGitRefusal.operationInProgress(
            operation, occasion: occasion,
            repositoryHash: HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory))
    }

    /// Step 2 (review B1): reads the symbolic HEAD once (`symbolic-ref --quiet HEAD`, through the hardened runner, whose
    /// location rule refuses a HEAD that names a ref through a link) and throws ``HostGitUnexpectedHead`` (after posting
    /// M17 with the verb `branch`) unless it names exactly `expecting`'s branch, by bytes, or is detached where
    /// `expecting` is `.detached`. A `symbolic-ref` that fails otherwise throws `GitError.commandFailed`.
    static func requireExpectedHead(
        git: GitRunner, workTree: String, expecting: ExpectedHead, occasion: HostGitCommitOccasion,
        location given: HostGitLocation? = nil
    ) async throws {
        if case .branch(let name) = expecting, !isBranchName(name) {
            throw GitError.commandFailed(
                command: "git update-ref", status: 128, stderr: "Nucleic has no usable name for the branch to commit to.")
        }
        let found = try await readSymbolicHead(git: git, workTree: workTree)
        switch expecting {
        case .branch:
            if let found, let wanted = expecting.refName, HostPathBytes.same(found, wanted) { return }
        case .detached:
            if found == nil { return }
        }
        let location = given ?? operationMarkers(workTree: workTree)?.location
        if let location {
            HostGitNotices.post(HostGitNotice(
                kind: .operationInProgress, commonDirectory: location.commonDirectory, workTree: workTree,
                redactedKeys: [], verb: HostGitUnexpectedHead.noticeVerb, detail: occasion.rawValue))
        }
        throw HostGitUnexpectedHead(expected: expecting, found: found, occasion: occasion, workTree: workTree)
    }

    /// Round 6g (review RD, RD6f-4; H3-D143): what the expected branch must hold after a porcelain call git reported done.
    enum PorcelainOutcome: Sendable, Equatable {
        /// The branch is exactly this commit (a fast-forward).
        case equals(String)
        /// The branch contains this commit (`merge-base --is-ancestor`) and, when given, is no longer `notEqual`.
        case contains(String, notEqual: String?)
    }

    /// Round 6g (review RD, RD6f-4; H3-D143): after a porcelain merge, fast-forward or rebase that git reported done, HEAD
    /// is read again (`symbolic-ref`, as ``requireExpectedHead(git:workTree:expecting:occasion:location:)`` reads it) and
    /// must still name `expecting`'s branch, by bytes (or be detached where `expecting` is `.detached`), and that branch's
    /// commit (read from `refs/heads/<name>` itself, never through HEAD) must satisfy `rule`; the commit is returned.
    /// Otherwise M17c is posted (kind `.operationInProgress`, verb ``HostGitUnexpectedHead/afterCallNoticeVerb``, detail
    /// `occasion.rawValue`) and ``HostGitUnexpectedHead`` is thrown with `afterCall: true`: git may have moved another
    /// branch than the app expected (an agent re-pointed HEAD while git ran). Nothing is undone here: a merge that landed
    /// on another branch cannot be undone safely; the caller records the outcome. A read that fails otherwise (HEAD that
    /// cannot be read, a `merge-base` that answers neither yes nor no) throws `GitError.commandFailed`.
    ///
    /// Round 6h (review Z, Z6g-19): the refusal names its cause. When HEAD still named `expecting`'s branch but that
    /// branch failed `rule` (it was moved while git ran, or a commit was added to it), the thrown value has `branchMoved`
    /// and the notice verb is ``HostGitUnexpectedHead/branchMovedNoticeVerb``; otherwise (HEAD changed) the verb stays
    /// ``HostGitUnexpectedHead/afterCallNoticeVerb``. `journaled` is passed on unchanged: true only where the caller
    /// records the refusal in the journal (`integrate`, the promotion's publication), so M17c says the operation stays in
    /// the recovery list only there.
    static func requireExpectedOutcome(
        git: GitRunner, workTree: String, expecting: ExpectedHead, occasion: HostGitCommitOccasion,
        rule: PorcelainOutcome, location given: HostGitLocation? = nil, journaled: Bool = false
    ) async throws -> String {
        if case .branch(let name) = expecting, !isBranchName(name) {
            throw GitError.commandFailed(
                command: "git update-ref", status: 128, stderr: "Nucleic has no usable name for the branch to commit to.")
        }
        let found = try await readSymbolicHead(git: git, workTree: workTree)
        let onExpected: Bool
        switch expecting {
        case .branch:
            if let found, let wanted = expecting.refName { onExpected = HostPathBytes.same(found, wanted) } else {
                onExpected = false
            }
        case .detached:
            onExpected = found == nil
        }
        if onExpected, let tip = try await readExpectedHead(git: git, workTree: workTree, expecting: expecting),
           try await outcomeHolds(rule, tip: tip, git: git, workTree: workTree)
        {
            return tip
        }
        // Round 6h (Z6g-19): HEAD named the expected branch, so it is the branch that failed the rule, not HEAD.
        let branchMoved = onExpected
        let location = given ?? operationMarkers(workTree: workTree)?.location
        if let location {
            HostGitNotices.post(HostGitNotice(
                kind: .operationInProgress, commonDirectory: location.commonDirectory, workTree: workTree,
                redactedKeys: [],
                verb: branchMoved ? HostGitUnexpectedHead.branchMovedNoticeVerb : HostGitUnexpectedHead.afterCallNoticeVerb,
                detail: occasion.rawValue))
        }
        throw HostGitUnexpectedHead(
            expected: expecting, found: found, occasion: occasion, workTree: workTree, afterCall: true,
            branchMoved: branchMoved, journaled: journaled)
    }

    /// Whether `tip` satisfies `rule`: ids compared by bytes; containment by `merge-base --is-ancestor` (status 0 yes,
    /// 1 no, anything else throws).
    private static func outcomeHolds(
        _ rule: PorcelainOutcome, tip: String, git: GitRunner, workTree: String
    ) async throws -> Bool {
        switch rule {
        case .equals(let commit):
            return HostPathBytes.same(tip, commit)
        case .contains(let commit, let notEqual):
            if let notEqual, HostPathBytes.same(tip, notEqual) { return false }
            if HostPathBytes.same(tip, commit) { return true }
            let answer = try await git.run(
                ["merge-base", "--is-ancestor", "--end-of-options", commit, tip], in: workTree)
            switch answer.status {
            case 0: return true
            case 1: return false
            default:
                throw GitError.commandFailed(
                    command: "git merge-base --is-ancestor", status: answer.status,
                    stderr: answer.stderr.isEmpty ? "the branch could not be compared" : answer.stderr)
            }
        }
    }

    /// Steps 2 and 3 for a caller that reads the parent when its operation begins (before staging): the check of the
    /// symbolic HEAD, then the expected branch's commit read from `refs/heads/<name>` itself (nil on an unborn branch),
    /// or HEAD's commit for a detached HEAD.
    static func resolveExpectedHead(
        git: GitRunner, workTree: String, expecting: ExpectedHead, occasion: HostGitCommitOccasion
    ) async throws -> String? {
        try await requireExpectedHead(git: git, workTree: workTree, expecting: expecting, occasion: occasion)
        return try await readExpectedHead(git: git, workTree: workTree, expecting: expecting)
    }

    /// The commit `expecting` names now: `refs/heads/<name>^{commit}`, nil when that ref does not exist (an unborn
    /// branch); for `.detached`, `HEAD^{commit}`. Anything else that does not resolve throws.
    private static func readExpectedHead(
        git: GitRunner, workTree: String, expecting: ExpectedHead
    ) async throws -> String? {
        let ref = expecting.refName ?? "HEAD"
        let resolved = try await git.run(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], in: workTree)
        let id = resolved.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.ok, !id.isEmpty { return id }
        guard expecting.refName != nil else {
            throw GitError.commandFailed(
                command: "git rev-parse --verify HEAD^{commit}", status: resolved.status,
                stderr: resolved.stderr.isEmpty ? "HEAD names no commit" : resolved.stderr)
        }
        let existing = try await git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", ref], in: workTree)
        guard !existing.ok else {
            throw GitError.commandFailed(
                command: "git rev-parse --verify \(ref)^{commit}", status: resolved.status,
                stderr: "the branch names no commit")
        }
        return nil
    }

    /// The ref the symbolic HEAD names (`refs/heads/…`, one final line feed cut), or nil when HEAD is detached
    /// (`symbolic-ref --quiet` exits 1 and prints nothing).
    static func readSymbolicHead(git: GitRunner, workTree: String) async throws -> String? {
        let result = try await git.run(["symbolic-ref", "--quiet", "HEAD"], in: workTree)
        if result.status == 1, result.stdout.isEmpty { return nil }
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git symbolic-ref HEAD", status: result.status,
                stderr: result.stderr.isEmpty ? "HEAD could not be read" : result.stderr)
        }
        var bytes = Array(result.stdout.utf8)
        if bytes.last == 0x0A { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A short branch name the app may put after `refs/heads/`: not empty, no NUL, no line break, not starting with `/`.
    /// git's own rules (`check-ref-format`) decide the rest at the swap.
    static func isBranchName(_ name: String) -> Bool {
        guard let first = name.utf8.first, first != HostPathBytes.slash else { return false }
        return !name.utf8.contains(where: { $0 == 0x00 || $0 == 0x0A || $0 == 0x0D })
    }

    /// Step 6: the commit object, `commit-tree <tree> [-p <parent>] <signing> -m <message>`, with `commitFlags` before
    /// the verb (identity, the managed key's format and program) and `commitEnvironment` (the managed key's askpass).
    /// `message` is passed as given: callers pass ``committedMessage(_:)``; an empty one refuses (review B15:
    /// `commit-tree -m ""` reads the message from its standard input). Returns the id `commit-tree` printed; a failed
    /// `commit-tree` (a signature that failed, say) throws `GitError.commandFailed` with git's text.
    static func writeCommitObject(
        git: GitRunner, workTree: String, tree: String, parent: String?, message: String,
        commitFlags: [String], commitEnvironment: [String: String]
    ) async throws -> String {
        guard !message.isEmpty else {
            throw GitError.commandFailed(
                command: "git commit-tree", status: 1, stderr: "Nucleic made no commit: the commit message is empty.")
        }
        let parents = parent.map { ["-p", $0] } ?? []
        let signing = try await signingArguments(
            git: git, commitFlags: commitFlags, commitEnvironment: commitEnvironment, workTree: workTree)
        let created = try await git.run(
            commitFlags + ["commit-tree", tree] + parents + signing + ["-m", message],
            in: workTree, env: commitEnvironment)
        let id = created.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard created.ok, !id.isEmpty else {
            throw GitError.commandFailed(
                command: "git commit-tree", status: created.status,
                stderr: created.stderr.isEmpty ? "commit-tree wrote no commit" : created.stderr)
        }
        return id
    }

    /// A compare-and-swap that lost: the expected branch (or the detached HEAD) no longer named the expected commit
    /// (someone moved it after it was read), or `update-ref` failed otherwise. Nothing moved.
    struct HeadMoved: Error, Sendable, CustomStringConvertible {
        let status: Int32
        let stderr: String
        var description: String { stderr.isEmpty ? "the branch moved before Nucleic's commit could be recorded" : stderr }
    }

    /// Step 7: `update-ref -m <reflog> refs/heads/<name> <new> <old>` for `.branch(name)` (never `HEAD`: review B1), or
    /// `update-ref --no-deref -m <reflog> HEAD <new> <old>` for `.detached` (HEAD itself is replaced, whatever it names;
    /// no branch moves). `<old>` is `from`, or empty (the ref must not exist yet) for an unborn branch. Throws
    /// ``HeadMoved`` when the swap does not happen.
    static func advanceHead(
        git: GitRunner, workTree: String, swapping expecting: ExpectedHead, to new: String, from old: String?,
        reflog: String
    ) async throws {
        let args: [String]
        switch expecting {
        case .branch:
            guard let ref = expecting.refName else { throw HeadMoved(status: 128, stderr: "no branch to move") }
            // Round 6f (RB-1 (a)): `--no-deref` right after the verb, so a symbolic ref an agent planted at `refs/heads/<name>`
            // is replaced, never followed to move whatever it names.
            args = ["update-ref", "--no-deref", "-m", reflog, ref, new, old ?? ""]
        case .detached:
            args = ["update-ref", "--no-deref", "-m", reflog, "HEAD", new, old ?? ""]
        }
        let moved = try await git.run(args, in: workTree)
        guard moved.ok else { throw HeadMoved(status: moved.status, stderr: moved.stderr) }
    }

    #if DEBUG
    /// Round 6f (review RB, RB-2; tests only): called with the site's name and the work tree at each place where the app
    /// re-reads HEAD (``requireExpectedHead(git:workTree:expecting:occasion:location:)``) right before a porcelain merge,
    /// fast-forward or rebase, immediately BEFORE that check, so a test can re-point HEAD in the very moment the check is
    /// for. It is a call of its own, apart from the check: taking the check away leaves the hook, so a test fails where
    /// the check is missing. Release builds compile none of it.
    @TaskLocal static var testBeforePorcelainHeadCheck: (@Sendable (_ site: String, _ workTree: String) -> Void)?
    #endif

    /// Round 6f (RB-2): the seam's call (see ``testBeforePorcelainHeadCheck``); empty in release builds.
    static func porcelainSiteReached(_ site: String, workTree: String) {
        #if DEBUG
        testBeforePorcelainHeadCheck?(site, workTree)
        #endif
    }

    #if DEBUG
    /// Round 6g (review RD, RD6f-4; tests only): called with the site's name and the work tree right AFTER each pre-check
    /// of HEAD before a porcelain merge, fast-forward or rebase passed, so a test can re-point HEAD in the window between
    /// the check and git's own read of HEAD: what only the check after the call
    /// (``requireExpectedOutcome(git:workTree:expecting:occasion:rule:location:)``) can see. Release builds compile none of
    /// it.
    @TaskLocal static var testAfterPorcelainHeadCheck: (@Sendable (_ site: String, _ workTree: String) -> Void)?
    #endif

    /// Round 6g (RD6f-4): the seam's call (see ``testAfterPorcelainHeadCheck``); empty in release builds.
    static func porcelainCheckPassed(_ site: String, workTree: String) {
        #if DEBUG
        testAfterPorcelainHeadCheck?(site, workTree)
        #endif
    }

    /// The message bytes `git commit -m <p1> -m <p2> …` records with its default clean-up for a message given with `-m`
    /// (`whitespace`: git's `strbuf_stripspace` without a comment prefix): the paragraphs joined by one empty line;
    /// trailing spaces, tabs, line feeds and carriage returns cut from every line (git's `isspace`); runs of empty lines
    /// made one; empty lines at the start and the end dropped; a final line end. `commit-tree` records its `-m` as given,
    /// so the commit object is the one porcelain made under git's default clean-up (V, 2.47.3: the same object id for 13
    /// messages the app produces, among them non-ASCII, trailers, CRLF, a leading `#`, with and without a final newline).
    /// `commit.cleanup` and `core.commentChar` are deliberately not applied (review B16: a user's `strip` or `verbatim`
    /// would have made porcelain's differ): `commit-tree` reads neither, so an agent's `core.commentChar` can no longer
    /// strip the trailer paragraph as a comment.
    static func committedMessage(_ paragraphs: [String]) -> String {
        // Bytes, as git works: a `\r\n` is one Swift `Character`, so a line split by characters would miss it.
        let joined = Array(paragraphs.joined(separator: "\n\n").utf8)
        let space: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var out: [UInt8] = []
        var empties = 0
        for line in joined.split(separator: 0x0A, omittingEmptySubsequences: false) {
            var end = line.endIndex
            while end > line.startIndex, space.contains(line[end - 1]) { end -= 1 }
            if end == line.startIndex {
                empties += 1
                continue
            }
            if empties > 0 && !out.isEmpty { out.append(0x0A) }
            empties = 0
            out.append(contentsOf: line[line.startIndex..<end])
            out.append(0x0A)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The reflog text `git commit` writes: `commit: ` and the first line of the recorded message (the same for a
    /// detached HEAD), or `commit (initial): ` for the first commit of a branch (V, 2.47.3). No app site amends.
    static func reflogMessage(_ message: String, initial: Bool = false) -> String {
        let subject = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return (initial ? "commit (initial): " : "commit: ") + subject
    }

    /// The signing option for `commit-tree`, which ignores `commit.gpgSign` (from the command line and from config) and
    /// so signs only when told to: no flag (unsigned), `-S` (the default key, as porcelain uses it) or `-S<key>`,
    /// exactly as a porcelain `commit` with the same profile and `commitFlags` would have signed
    /// (honest-use review H1-4). The answer is the runner's (`HostGitHardening.signingDecision`): the caller's `-c`
    /// flags first (the managed key, or `.forceOff`'s `commit.gpgsign=false`), then the profile's pins of the user's own
    /// signing settings. `gpg.format`, the program and the key stay `-c` flags and pins, which `commit-tree` reads as
    /// porcelain does (V, 2.47.3: `commit -S` by config, `commit-tree -S` and `commit-tree --gpg-sign=<key>` give the
    /// same signed object, which verifies).
    static func signingArguments(
        git: GitRunner, commitFlags: [String], commitEnvironment: [String: String], workTree: String
    ) async throws -> [String] {
        // 6d: `GitRunner.signingDecision(commitArguments:in:env:)` resolves the location and computes the user's
        // programs and the exemption exactly as `prepareHardened` does for a `commit` at `workTree`, then answers with
        // `HostGitHardening.signingDecision`. Unsigned passes no flag: `commit-tree` signs only when told to.
        switch try await git.signingDecision(
            commitArguments: commitFlags + ["commit-tree"], in: workTree, env: commitEnvironment)
        {
        case .unsigned:
            return []
        case .signedWithDefaultKey:
            return ["-S"]
        case .signed(let key):
            return ["-S\(key)"]
        }
    }
}

#if DEBUG
extension HostGitPlumbingCommit {
    /// Tests only (review B1): called with the work tree between the one read of the symbolic HEAD and the swap, so a
    /// test can re-point HEAD there. Release builds compile none of it.
    @TaskLocal static var testBeforeSwap: (@Sendable (String) async -> Void)?
}
#endif

// MARK: - A HEAD that is not on the expected branch (round 6e, review B1)

/// The commit refused because HEAD does not name the branch the app's own records expect (or is not detached where the
/// caller works on a detached HEAD): nothing was committed and no ref moved. The text names the folder of the worktree
/// and both refs, escaped and bounded (`HostGitRefusal.unexpectedHeadText`); the banner (M17 with the verb `branch`)
/// names the folder only.
struct HostGitUnexpectedHead: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    /// The notice's `verb` for this refusal (kind `operationInProgress`): never one of git's operation verbs.
    static let noticeVerb = "branch"
    /// Round 6g (review RD, RD6f-4; H3-D143): the notice verb of the refusal raised AFTER a porcelain call (M17c).
    static let afterCallNoticeVerb = "branch-after"
    /// Round 6h (Z6g-19): the notice verb when HEAD still named the branch but the branch failed the rule.
    static let branchMovedNoticeVerb = "branch-moved"
    /// Round 6g: the attention reason a journaled operation records for it (the app's fixed words).
    static let attentionReason = "HEAD was changed while git ran, so git may have changed another branch than Nucleic expected"

    let expected: HostGitPlumbingCommit.ExpectedHead
    /// The ref HEAD named (`refs/heads/…`), or nil when it was detached.
    let found: String?
    let occasion: HostGitCommitOccasion
    let workTree: String
    /// Round 6g: true when HEAD (or the expected branch) was found wrong after the call, not before it.
    var afterCall: Bool = false
    /// Round 6h (Z6g-19): HEAD named the expected branch after the call, but that branch failed the site's rule.
    var branchMoved: Bool = false
    /// Round 6h (Z6g-19): the refused operation is journaled (it stays in the recovery list).
    var journaled: Bool = false

    var description: String {
        if afterCall {
            return HostGitRefusal.unexpectedHeadAfterCallText(
                occasion: occasion, subject: HostGitRefusal.thisRepository,
                folder: HostGitRefusal.folderName(of: workTree), state: state,
                branchMoved: branchMoved, journaled: journaled)
        }
        return HostGitRefusal.unexpectedHeadText(
            occasion: occasion, subject: HostGitRefusal.thisRepository,
            folder: HostGitRefusal.folderName(of: workTree), state: state)
    }

    var errorDescription: String? { description }

    /// What HEAD was and what was expected, names shown escaped and bounded.
    private var state: String {
        let wanted: String
        switch expected {
        case .branch(let name): wanted = "the branch " + HostGitRefusal.shownName(name)
        case .detached: wanted = "a detached HEAD"
        }
        let actual: String
        if let found {
            let short = found.utf8.starts(with: "refs/heads/".utf8)
                ? String(decoding: Array(found.utf8.dropFirst("refs/heads/".utf8.count)), as: UTF8.self) : found
            actual = "it is on " + HostGitRefusal.shownName(short)
        } else {
            actual = "its HEAD is detached"
        }
        return "\(actual), where Nucleic expects \(wanted)"
    }
}

// MARK: - Aborts that meet an autostash (delta review 8 F1, round 6d item 2; round 6e item 5)

/// An abort (`rebase --abort`, or a `merge --abort` a caller still runs) the runner refused because the git directory
/// holds an autostash: git would bring the set-aside changes back in a repository agents can change. The operation is
/// left as it is for the user; nothing retries it in this run. The text is M16b (`HostGitRecoveryTexts.autostashKept`
/// for a merge, `rebaseAutostashKept` for a rebase), naming the folder (round 6e, review B5); the runner has already
/// posted M16 for the refusal. Round 6e: the app's own merges are no longer aborted this way
/// (``HostGitPlumbingCommit/endAppMerge(git:in:)``).
struct HostGitAutostashKept: Error, Sendable, Equatable, CustomStringConvertible {
    /// git's verb of the refused abort (`merge` or `rebase`).
    let verb: String
    /// The work tree the abort ran in (named in the text by its last folder only), or nil.
    var workTree: String? = nil

    var description: String { text(folder: workTree.map { HostGitRefusal.folderName(of: $0) }) }

    /// The same text without the folder: the reason a journal settlement carries (a fixed text the recovery list can
    /// recognise as the app's own; the record already names the checkout).
    var recoveryReason: String { text(folder: nil) }

    private func text(folder: String?) -> String {
        verb == "rebase"
            ? HostGitRecoveryTexts.rebaseAutostashKept(subject: HostGitRefusal.thisRepository, folder: folder)
            : HostGitRecoveryTexts.autostashKept(subject: HostGitRefusal.thisRepository, folder: folder)
    }
}

extension HostGitPlumbingCommit {
    /// Runs the abort `args` in `cwd`, as `git.run` would, except that the runner's autostash refusal
    /// (`HostGitRefusal.autostashPresent`) is turned into ``HostGitAutostashKept`` (logged once). Every other result
    /// and error passes through unchanged. Round 6e: used for `rebase --abort` (which has no form that only stores the
    /// autostash); a merge the app itself started is ended with ``endAppMerge(git:in:)``.
    static func abort(git: GitRunner, _ args: [String], in cwd: String) async throws -> GitCommandResult {
        do {
            return try await git.run(args, in: cwd)
        } catch let refusal as HostGitRefusal {
            guard case .autostashPresent = refusal else { throw refusal }
            let verb = args.first ?? "merge"
            plumbingCommitLog.notice("abort refused: autostash kept verb=\(verb, privacy: .public)")
            throw HostGitAutostashKept(verb: verb, workTree: cwd)
        }
    }

    /// Round 6e (review B5 and its answer on `reset --merge`, V 2.47.3): ends a merge the APP itself started in `cwd`
    /// (the trunk's resync, a ship's merge, the chat's resync and update from its parent, launch recovery of the trunk,
    /// a journal record of the app's merge). Only when `MERGE_HEAD` is present (looked at by descriptor, as the commit's
    /// look): `git reset --merge`, which is what `merge --abort` runs (unstaged changes that the merge did not touch are
    /// kept, staged ones of the merge undone) except that an autostash (`MERGE_AUTOSTASH`, loose or packed, honest or
    /// planted) is only STORED in the stash list as `autostash` (`git stash store`), never applied; one that is not a
    /// stash is dropped with git's error and the reset still succeeds. The runner leaves `reset` ungated for exactly
    /// this (round 6e E1). Returns nil when no merge is in progress (a `reset --merge` there would undo staged
    /// changes); git's result otherwise. A loose `MERGE_AUTOSTASH` beside it is logged (its stash entry is then the
    /// user's to look at); the app's own stash handling finds its entries by their unique label, never by
    /// `autostash`.
    @discardableResult
    static func endAppMerge(git: GitRunner, in cwd: String) async throws -> GitCommandResult? {
        guard let found = lookInGitDirectory(workTree: cwd, names: ["MERGE_HEAD", "MERGE_AUTOSTASH"]) else {
            throw GitError.commandFailed(
                command: "git reset --merge", status: 128, stderr: "fatal: cannot inspect the git directory.\n")
        }
        guard found.exists[0] else { return nil }
        if found.exists[1] {
            let hash = HostGitNotices.repositoryHash(commonDirectory: found.location.commonDirectory)
            plumbingCommitLog.notice("merge ended: autostash stored repo=\(hash, privacy: .public)")
        }
        return try await git.run(["reset", "--merge"], in: cwd)
    }

    /// Round 6h (H3-D170): ends a rebase stopped in `cwd` without bringing an autostash back: `rebase --quit` through the
    /// runner (it stores the autostash in the stash list), then, when `branch` is a usable branch name, `symbolic-ref HEAD
    /// refs/heads/<branch>` (HEAD only; files and index untouched). Throws git's failure.
    ///
    /// Round 6h (W4): both calls go through the hardened runner, so the location rule's checks run before each (the rebase
    /// state folders and their files, `refs/stash` and `logs/refs/stash`, `logs/HEAD`; a refusal is thrown and git does
    /// not run). The runner's autostash gate lets the lone `rebase --quit` through (it only STORES the autostash, as
    /// `git stash store`, never applies it). `--quit` leaves HEAD detached at the commit the rebase had reached, the files
    /// and the index as they are (unmerged entries included). The second call points HEAD back at the chat's branch
    /// without checking anything out; the branch itself is not moved (it still names the commit it named before the
    /// rebase). A `branch` that is not a usable name skips it: HEAD then stays detached (round 6i: said so by the
    /// outcome), which the recovery list and the next ship's checks show. Nothing else runs: no `--continue`, no `--abort`, no checkout, no stash apply.
    /// A `--quit` that git refuses (no rebase in progress) throws `GitError.commandFailed` and nothing else runs.
    ///
    /// Round 6i (T6h-6; H3-D180): the branch is no longer optional (the caller refuses a missing or unusable one before
    /// anything runs) and the result says how far the call got. A `--quit` that fails still throws, and nothing was ended.
    /// Once the rebase IS ended, nothing throws any more: a `symbolic-ref` that fails (or a branch name that cannot be
    /// used) returns ``EndRebaseOutcome/endedHeadNotRestored(reason:)``, because "couldn't end the rebase" would be false
    /// (the rebase is over and its autostash is already in the stash list). Round 6j (Z6i-8): a cancellation after
    /// `--quit` returns the outcome too (reason "the operation was cancelled"); only a cancellation before it throws.
    static func endRebaseKeepingChanges(git: GitRunner, in cwd: String, branch: String) async throws -> EndRebaseOutcome {
        let quit = try await git.run(["rebase", "--quit"], in: cwd)
        guard quit.ok else {
            throw GitError.commandFailed(command: "git rebase --quit", status: quit.status, stderr: quit.stderr)
        }
        guard isBranchName(branch) else {
            plumbingCommitLog.notice("rebase ended: HEAD left detached (no usable branch name)")
            return .endedHeadNotRestored(reason: "the recorded branch name can't be used")
        }
        do {
            try await git.checked(["symbolic-ref", "HEAD", "refs/heads/" + branch], in: cwd)
        } catch is CancellationError {
            // Round 6j (Z6i-8): the rebase IS over, so a cancellation here is reported as such, never thrown.
            plumbingCommitLog.notice("rebase ended: HEAD not restored (cancelled)")
            return .endedHeadNotRestored(reason: "the operation was cancelled")
        } catch {
            plumbingCommitLog.notice("rebase ended: HEAD not restored")
            return .endedHeadNotRestored(reason: "\(error)")
        }
        return .ended
    }

    /// Round 6i (T6h-6; H3-D180): how far ``endRebaseKeepingChanges(git:in:branch:)`` got once `rebase --quit` succeeded.
    enum EndRebaseOutcome: Sendable, Equatable {
        /// The rebase ended and HEAD names the branch again.
        case ended
        /// The rebase ended (its autostash is in the stash list) but HEAD could not be pointed back at the branch;
        /// `reason` is git's own words (``GitError`` describes itself without its command) or the app's fixed reason.
        case endedHeadNotRestored(reason: String)
    }

    /// Round 6i (T6h-4; H3-D180): the branch a rebase stopped in the checkout at `workTree` was working on, as git recorded
    /// it: the one line of `rebase-merge/head-name` (`refs/heads/<branch>`; a detached rebase records `detached HEAD`),
    /// read through held descriptors only. The git folder is the one ``operationMarkers(workTree:)`` found (the location
    /// rule's), opened by `WorktreeFolders.open(_, creating: false)` (no link at any component below a root, held), then
    /// `rebase-merge` as a child (`O_NOFOLLOW` through the held descriptor: a link or a non-folder there is nil), then
    /// `head-name` by `readRegularFile` (4096 bytes at most, `O_NOFOLLOW`, regular files only). One trailing line feed
    /// is dropped. Nil on every failure, including a rebase that is not a merge-backend rebase (`rebase-apply`).
    static func stoppedRebaseBranch(workTree: String) -> String? {
        #if os(Windows)
        return nil
        #else
        guard let found = operationMarkers(workTree: workTree),
              let gitFolder = try? WorktreeFolders.open(found.location.gitDirectory, creating: false),
              let rebaseFolder = try? gitFolder.openChild(named: "rebase-merge"),
              let data = try? HostGitDescriptorFiles.readRegularFile(
                  named: "head-name", in: rebaseFolder.descriptor, limit: 4096)
        else { return nil }
        var bytes = Array(data)
        if bytes.last == 0x0A { bytes.removeLast() }
        guard !bytes.isEmpty else { return nil }
        return String(bytes: bytes, encoding: .utf8)
        #endif
    }
}

private let plumbingCommitLog = Logger(subsystem: "com.nucleic", category: "host-git")
