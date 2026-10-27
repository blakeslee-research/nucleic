import Foundation
import HydrangeaCore

// Journaled, isolated nvrsion promotions (D9, `docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`).
//
// Before this, a promotion ran `merge --squash` / `checkout <trunk> -- files` / `commit` /
// `reset --hard` in the user's root checkout whenever the root happened to sit on `base`, and
// force-cleaned (`checkout --force`, `clean -ffd`) a reused `.nucleic/promote` worktree
// otherwise. Neither looked at what the checkout held, so uncommitted tracked edits, a staged
// change set or a half-finished merge went into the promotion commit or were reset away.
//
// A promotion is now a transaction:
//   1. refuse before touching anything: an unreadable journal or worktree list, an unresolved
//      promotion for the same ref, a checkout that holds `base` and is mid-operation, has tracked
//      or staged changes, or is not at the captured base commit;
//   2. build the commit in a private detached worktree unique to the operation, cut at the
//      captured base commit — never in a user checkout, never in a reused tree;
//   3. pin the commit under `refs/nucleic-recovery/<op>/commit`, then publish with a
//      compare-and-swap: `update-ref <base> <commit> <captured>` when no worktree holds `base`,
//      otherwise `merge --ff-only` in the holder, which moves ref, index and tree together and
//      refuses on divergence or on an untracked file it would overwrite;
//   4. remove the private worktree and release the pin.
// Each step is journaled before it is taken, so a kill anywhere is finished by the same
// ``GitPromotionReconciler`` that ends the uninterrupted run.

/// Why a promotion stopped before (or instead of) changing anything that matters.
public enum GitPromotionError: Error, Sendable, Equatable, CustomStringConvertible {
    case baseMissing(String)
    /// `git worktree list` failed: whether `base` is checked out somewhere is unknown.
    case worktreesUnreadable(String)
    case multipleHolders(base: String, paths: [String])
    /// The checkout that holds `base` is mid-operation, unreadable, or has tracked/staged changes.
    case holderUnsafe(path: String, why: String)
    /// The holder is no longer the checkout, or no longer at the commit, the promotion captured.
    case holderChanged(String)
    case baseMoved(base: String, expected: String, actual: String)
    /// An unresolved promotion (or other operation) on the same ref or checkout.
    case pendingRecovery(operationIDs: [String], ref: String)
    /// The fast-forward would overwrite untracked files; nothing was changed.
    case untrackedWouldBeOverwritten(holder: String, files: [String])
    /// A promotion branch holds commits the promotion did not make and no other ref has.
    case branchHoldsOtherWork(branch: String, tip: String)
    case branchCheckedOut(branch: String, path: String)
    case workspaceFailed(String)
    case publishFailed(String)

    public var description: String {
        switch self {
        case .baseMissing(let base): return "base branch \(base) does not exist"
        case .worktreesUnreadable(let why):
            return "refusing to promote: the worktree list could not be read (\(why))"
        case .multipleHolders(let base, let paths):
            return "refusing to promote: \(base) is checked out in several worktrees (\(paths.joined(separator: ", ")))"
        case .holderUnsafe(let path, let why):
            return "refusing to promote: \(path) holds the base branch and is not safe to update: \(why)"
        case .holderChanged(let why): return "refusing to promote: the checkout holding the base branch changed (\(why))"
        case .baseMoved(let base, let expected, let actual):
            return "base branch \(base) moved from \(expected) to \(actual) during the promotion; nothing was published"
        case .pendingRecovery(let ops, let ref):
            return "refusing to promote onto \(ref): interrupted git operation(s) \(ops.joined(separator: ", ")) need recovery first"
        case .untrackedWouldBeOverwritten(let holder, let files):
            return "refusing to promote: untracked files in \(holder) would be overwritten (\(files.prefix(5).joined(separator: ", "))"
                + (files.count > 5 ? ", +\(files.count - 5) more" : "") + "); nothing was changed"
        case .branchHoldsOtherWork(let branch, let tip):
            return "refusing to reset \(branch) (at \(tip)): it holds commits no other branch has and that are not promotion output"
        case .branchCheckedOut(let branch, let path):
            return "refusing to promote: \(branch) is checked out at \(path)"
        case .workspaceFailed(let why): return "could not prepare the promotion worktree: \(why)"
        case .publishFailed(let why): return "could not publish the promotion: \(why)"
        }
    }
}

/// Read-only probes the promotion transaction and its reconciler share.
public enum GitPromotionSafety {
    /// One entry of `git worktree list --porcelain`.
    public struct WorktreeEntry: Sendable, Equatable {
        public var path: String
        public var head: String?
        /// `refs/heads/<name>`, nil when detached or bare.
        public var branch: String?
        public var isBare = false
        public var isLocked = false
        public var isPrunable = false
    }

    /// Every worktree of the repository containing `cwd`, the main one included. A failing
    /// listing throws: "no worktree holds `base`" must never be concluded from a failed read.
    public static func worktrees(in cwd: String, git: GitRunner) async throws -> [WorktreeEntry] {
        let result: GitCommandResult
        do { result = try await git.run(["worktree", "list", "--porcelain"], in: cwd) } catch {
            throw GitPromotionError.worktreesUnreadable("\(error)")
        }
        guard result.ok else {
            throw GitPromotionError.worktreesUnreadable(
                result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return parseWorktrees(result.stdout)
    }

    /// The records of `git worktree list --porcelain`: blank-line separated blocks of
    /// `worktree <path>`, `HEAD <oid>`, `branch <ref>` | `detached` | `bare`, `locked`, `prunable`.
    static func parseWorktrees(_ porcelain: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        var current: WorktreeEntry?
        func flush() {
            if let entry = current { entries.append(entry) }
            current = nil
        }
        for line in porcelain.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                flush()
                current = WorktreeEntry(path: String(line.dropFirst("worktree ".count)))
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                current?.branch = String(line.dropFirst("branch ".count))
            } else if line == "bare" {
                current?.isBare = true
            } else if line.hasPrefix("locked") {
                current?.isLocked = true
            } else if line.hasPrefix("prunable") {
                current?.isPrunable = true
            } else if line.isEmpty {
                flush()
            }
        }
        flush()
        return entries
    }

    /// The worktrees that hold `ref`: those with it checked out, and those whose HEAD is detached
    /// *because* a rebase or bisect of it is in flight (`git worktree list` shows those as
    /// detached, but the operation will move the branch when it finishes). A worktree whose state
    /// directory cannot be read is not guessed at; it is simply not listed as a holder.
    static func holders(of ref: String, in entries: [WorktreeEntry]) -> [WorktreeEntry] {
        let short = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        return entries.filter { entry in
            if entry.branch == ref { return true }
            guard entry.branch == nil, !entry.isBare, !entry.isPrunable,
                  let gitDir = HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree: entry.path)
            else { return false }
            func read(_ name: String) -> String? {
                (try? String(
                    contentsOfFile: (gitDir as NSString).appendingPathComponent(name), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return read("rebase-merge/head-name") == ref || read("rebase-apply/head-name") == ref
                || read("BISECT_START") == short
        }
    }

    /// `ref`'s commit; nil only for a clean "no such ref" (exit 1), any other failure throws.
    static func resolveCommit(_ ref: String, in cwd: String, git: GitRunner) async throws -> String? {
        let result = try await git.run(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"], in: cwd)
        if result.ok { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard result.status == 1 else {
            throw GitError.commandFailed(
                command: "git rev-parse \(ref)", status: result.status, stderr: result.stderr)
        }
        return nil
    }

    static func isAncestor(_ oid: String, of ref: String, in cwd: String, git: GitRunner) async throws -> Bool {
        let result = try await git.run(["merge-base", "--is-ancestor", oid, ref], in: cwd)
        guard result.status == 0 || result.status == 1 else {
            throw GitError.commandFailed(
                command: "git merge-base --is-ancestor", status: result.status, stderr: result.stderr)
        }
        return result.ok
    }

    /// Tracked or staged changes in `path` (`status --porcelain --untracked-files=no`), or nil
    /// when git could not say. Untracked files are deliberately not counted: a fast-forward does
    /// not touch them, and git itself refuses when it would overwrite one.
    static func trackedChanges(in path: String, git: GitRunner) async -> [String]? {
        guard let result = try? await git.run(
            ["status", "--porcelain", "--untracked-files=no"], in: path), result.ok
        else { return nil }
        return result.stdout.split(separator: "\n").map(String.init)
    }

    /// Throw unless `holder` — a checkout of `base` — can have `base` fast-forwarded under it:
    /// readable, no operation in flight, no unmerged entries, no tracked or staged changes, no
    /// index lock, and still at exactly `baseOID` on `base`.
    static func requireHolderReady(
        _ holder: WorktreeEntry, base: String, baseOID: String, git: GitRunner
    ) async throws {
        let path = GitOperationSafety.canonicalPath(holder.path)
        guard !holder.isPrunable, FileManager.default.fileExists(atPath: holder.path) else {
            throw GitPromotionError.holderUnsafe(path: path, why: "its directory is missing")
        }
        let probe = await GitOperationSafety.probe(holder.path, git: git)
        guard probe.isSettled else {
            throw GitPromotionError.holderUnsafe(
                path: path, why: probe.blockers.map(\.description).joined(separator: "; "))
        }
        guard !probe.indexLocked else {
            throw GitPromotionError.holderUnsafe(path: path, why: "another git process holds index.lock")
        }
        guard probe.headBranch == base, probe.headOID == baseOID else {
            throw GitPromotionError.holderChanged(
                "\(path) is at \(probe.headOID ?? "?") on \(probe.headBranch ?? "a detached HEAD"), "
                    + "expected \(baseOID) on \(base)")
        }
        guard let dirty = await trackedChanges(in: holder.path, git: git) else {
            throw GitPromotionError.holderUnsafe(path: path, why: "git status failed")
        }
        guard dirty.isEmpty else {
            throw GitPromotionError.holderUnsafe(
                path: path,
                why: "uncommitted tracked or staged changes: "
                    + dirty.prefix(5).joined(separator: ", ")
                    + (dirty.count > 5 ? " (+\(dirty.count - 5) more)" : ""))
        }
    }

    /// Whether `record` stops a new promotion onto `serialRef` (and, given, an operation on the
    /// checkout at `checkoutPath`). A promotion record without its detail is unreadable intent
    /// and blocks.
    static func blocksPromotion(
        _ record: GitOperationRecord, serialRef: String, checkoutPath: String?
    ) -> Bool {
        guard record.acknowledgedAt == nil, record.phase != .completed, record.phase != .retained
        else { return false }
        if record.kind == GitOperationRecord.promoteKind {
            guard let promotion = record.promotion else { return true }
            if promotion.baseRef == serialRef { return true }
        }
        if let checkoutPath, record.blocks(checkoutPath: checkoutPath) { return true }
        return false
    }

    /// Settle what can be proven, then throw unless nothing unresolved remains for `serialRef` /
    /// `checkoutPath`. An unreadable journal entry or directory is "unknown", never "nothing
    /// pending".
    static func requireNoPendingPromotion(
        _ journal: GitOperationJournal, git: GitRunner, serialRef: String, checkoutPath: String?
    ) async throws {
        var pending: [String] = []
        for settlement in await GitPromotionReconciler(git: git).settleAll(in: journal) {
            switch settlement {
            case .unreadable(let path, _):
                pending.append((path as NSString).lastPathComponent)
            case .ownedElsewhere(let record), .deferred(let record, _), .needsAttention(let record):
                if blocksPromotion(record, serialRef: serialRef, checkoutPath: checkoutPath) {
                    pending.append(record.operationID)
                }
            case .foreign, .completed, .retained:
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
                if blocksPromotion(record, serialRef: serialRef, checkoutPath: checkoutPath) {
                    pending.append(record.operationID)
                }
            }
        }
        guard pending.isEmpty else {
            throw GitPromotionError.pendingRecovery(
                operationIDs: Array(Set(pending)).sorted(), ref: serialRef)
        }
    }

    /// The paths a "would be overwritten" refusal names, nil when `stderr` is something else.
    static func untrackedOverwritten(in stderr: String) -> [String]? {
        guard stderr.contains("untracked working tree files would be overwritten") else { return nil }
        var files: [String] = []
        var inList = false
        for line in stderr.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.contains("untracked working tree files would be overwritten") {
                inList = true
            } else if inList, line.hasPrefix("\t") || line.hasPrefix("    ") {
                files.append(line.trimmingCharacters(in: .whitespaces))
            } else if inList {
                break
            }
        }
        return files
    }
}

// MARK: - The transaction

/// Starts promotion transactions.
public struct GitPromotion: Sendable {
    let git: GitRunner

    public init(git: GitRunner) { self.git = git }

    public struct Request: Sendable {
        public var flavor: GitOperationRecord.PromotionState.Flavor
        public var root: String
        public var trunkPath: String
        public var trunkBranch: String
        public var base: String
        /// `branch` flavor only: the branch the promotion builds.
        public var branchName: String?
        /// Where private worktrees go: `<repo>/.nucleic/promotions`.
        public var workspaceParent: String
        /// Worktrees of older builds that may still hold `branchName` checked out; removed
        /// without `--force` (so only when clean) before the branch is cut again.
        public var legacyWorkspaces: [String] = []

        public init(
            flavor: GitOperationRecord.PromotionState.Flavor, root: String, trunkPath: String,
            trunkBranch: String, base: String, branchName: String? = nil, workspaceParent: String,
            legacyWorkspaces: [String] = []
        ) {
            self.flavor = flavor
            self.root = root
            self.trunkPath = trunkPath
            self.trunkBranch = trunkBranch
            self.base = base
            self.branchName = branchName
            self.workspaceParent = workspaceParent
            self.legacyWorkspaces = legacyWorkspaces
        }
    }

    /// Run every pre-flight check, journal the intent, and stand up the private worktree. Throws
    /// before anything outside the journal and the private worktree was touched.
    public func begin(_ request: Request) async throws -> GitPromotionTransaction {
        let root = request.root
        let baseRef = "refs/heads/\(request.base)"
        guard let baseOID = try await GitPromotionSafety.resolveCommit(baseRef, in: root, git: git) else {
            throw GitPromotionError.baseMissing(request.base)
        }
        let journal = try await GitOperationJournal.forRepository(at: root, git: git)
        var entries = try await GitPromotionSafety.worktrees(in: root, git: git)

        let serialRef: String
        var holder: GitPromotionSafety.WorktreeEntry?
        var priorTip: String?
        if request.flavor == .branch {
            guard let name = request.branchName else { throw GitPromotionError.workspaceFailed("no branch name") }
            serialRef = "refs/heads/\(name)"
            if let held = entries.first(where: { $0.branch == serialRef }) {
                // A tree of an older build parked on the branch: adopt it only if git agrees it
                // is clean (a plain `worktree remove` refuses otherwise).
                let canonical = GitOperationSafety.canonicalPath(held.path)
                guard request.legacyWorkspaces.contains(where: {
                    GitOperationSafety.canonicalPath($0) == canonical
                }), (try? await git.run(["worktree", "remove", held.path], in: root))?.ok == true
                else { throw GitPromotionError.branchCheckedOut(branch: name, path: canonical) }
                entries = try await GitPromotionSafety.worktrees(in: root, git: git)
                if let still = entries.first(where: { $0.branch == serialRef }) {
                    throw GitPromotionError.branchCheckedOut(
                        branch: name, path: GitOperationSafety.canonicalPath(still.path))
                }
            }
            priorTip = try await GitPromotionSafety.resolveCommit(serialRef, in: root, git: git)
            if let prior = priorTip {
                try await requireDisposableBranch(name, tip: prior, baseOID: baseOID, in: root)
            }
        } else {
            serialRef = baseRef
            let held = GitPromotionSafety.holders(of: baseRef, in: entries)
            guard held.count <= 1 else {
                throw GitPromotionError.multipleHolders(
                    base: request.base, paths: held.map { GitOperationSafety.canonicalPath($0.path) })
            }
            holder = held.first
        }

        try await GitPromotionSafety.requireNoPendingPromotion(
            journal, git: git, serialRef: serialRef,
            checkoutPath: holder.map { GitOperationSafety.canonicalPath($0.path) })
        if let holder {
            try await GitPromotionSafety.requireHolderReady(
                holder, base: request.base, baseOID: baseOID, git: git)
        }

        let opID = GitOperationJournal.newOperationID()
        try FileManager.default.createDirectory(
            atPath: request.workspaceParent, withIntermediateDirectories: true)
        let workspace = (GitOperationSafety.canonicalPath(request.workspaceParent) as NSString)
            .appendingPathComponent(opID)
        let holderPath = holder.map { GitOperationSafety.canonicalPath($0.path) }
        var targetCheckout = GitOperationSafety.CheckoutIdentity(
            worktreePath: holderPath ?? workspace, gitDir: "", commonDir: journal.commonDir)
        if let holder, let found = await GitOperationSafety.identity(of: holder.path, git: git) {
            targetCheckout = found
        }
        let trunkIdentity = await GitOperationSafety.identity(of: request.trunkPath, git: git)
            ?? .init(
                worktreePath: GitOperationSafety.canonicalPath(request.trunkPath), gitDir: "",
                commonDir: journal.commonDir)
        let trunkTip = try await GitPromotionSafety.resolveCommit(
            request.trunkBranch, in: root, git: git)
        let started = Date()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: opID,
            kind: GitOperationRecord.promoteKind, createdAt: started, updatedAt: started,
            owner: .current, commonDir: journal.commonDir,
            target: .init(
                checkout: targetCheckout, ref: serialRef, oidBefore: baseOID,
                originalBranch: holder == nil ? nil : request.base,
                originalHeadOID: holder == nil ? nil : baseOID),
            source: .init(checkout: trunkIdentity, branch: request.trunkBranch, oid: trunkTip ?? ""),
            strategy: request.flavor.rawValue, commitMessage: "", stash: nil, resultOID: nil,
            resync: nil, phase: .intent, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .intent, at: started)],
            promotion: .init(
                flavor: request.flavor, step: .intent, repoRoot: root, baseRef: serialRef,
                baseOID: baseOID, workspacePath: workspace, holderPath: holderPath,
                branchName: request.branchName, priorTip: priorTip,
                priorTipRef: priorTip == nil ? nil : GitOperationJournal.recoveryRef(opID, "prior"),
                commitOID: nil,
                commitRef: request.flavor == .branch ? nil : GitOperationJournal.recoveryRef(opID, "commit"),
                cleanupStarted: nil, note: nil)))
        let transaction = GitPromotionTransaction(
            lease: lease, git: git, holderBase: request.base)
        do {
            try transaction.crossing(.promoteIntent)
            if let prior = priorTip, let ref = lease.record.promotion?.priorTipRef {
                try await GitStashLedger(git: git).pin(prior, as: ref, in: root)
                try transaction.crossing(.promotePinned)
            }
            try lease.update { $0.promotion?.step = .workspaceIntent }
            let add: GitCommandResult
            if request.flavor == .branch, let name = request.branchName {
                add = try await git.run(
                    ["worktree", "add", "-B", name, workspace, baseOID], in: root)
            } else {
                add = try await git.run(["worktree", "add", "--detach", workspace, baseOID], in: root)
            }
            guard add.ok else {
                throw GitPromotionError.workspaceFailed(
                    add.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            try transaction.crossing(.promoteWorkspace)
            try lease.update { $0.promotion?.step = .workspace }
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            // Nothing of ours is left to protect beyond the pins, which the conclusion settles.
            _ = try? await transaction.finish()
            throw error
        }
        return transaction
    }

    /// A branch a promotion is about to reset must not hold work nothing else has: its tip must
    /// already be in `base`, reachable from another ref (a pushed PR branch), or consist only of
    /// earlier promotion output (which the retry regenerates).
    private func requireDisposableBranch(
        _ name: String, tip: String, baseOID: String, in root: String
    ) async throws {
        if try await GitPromotionSafety.isAncestor(tip, of: baseOID, in: root, git: git) { return }
        let refs = try await git.checked(
            ["for-each-ref", "--contains", tip, "--format=%(refname)", "refs/heads", "refs/remotes"],
            in: root)
        if refs.split(separator: "\n").contains(where: { $0 != "refs/heads/\(name)" }) { return }
        let log = try await git.checked(
            ["log", "--format=%H%x09%(trailers:key=Nucleic-Promote,valueonly,separator=%x2C)",
             "\(baseOID)..\(tip)"], in: root)
        let lines = log.split(separator: "\n").map(String.init)
        let promoteOnly = !lines.isEmpty && lines.allSatisfy {
            let parts = $0.split(separator: "\t", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[1].trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard promoteOnly else { throw GitPromotionError.branchHoldsOtherWork(branch: name, tip: tip) }
    }
}

/// One journaled promotion in flight. Not thread-safe by itself: the caller runs it inside the
/// trunk's serial gate.
public final class GitPromotionTransaction: @unchecked Sendable {
    public let lease: GitOperationLease
    let git: GitRunner
    private let base: String

    init(lease: GitOperationLease, git: GitRunner, holderBase: String) {
        self.lease = lease
        self.git = git
        self.base = holderBase
    }

    var promotion: GitOperationRecord.PromotionState { lease.record.promotion! }
    /// The private worktree to build in.
    public var workspacePath: String { promotion.workspacePath }
    /// `base`'s commit when the promotion began; the compare-and-swap old value.
    public var baseOID: String { promotion.baseOID }
    public var operationID: String { lease.record.operationID }

    /// A crash-test checkpoint; a simulated kill releases the lease exactly as process death.
    func crossing(_ checkpoint: GitOperationCheckpoint) throws {
        do { try lease.checkpoint(checkpoint) } catch {
            lease.abandon()
            throw error
        }
    }

    /// The promotion commit now exists (in the private worktree or on the promotion branch):
    /// pin it, then journal it.
    public func recordCommit(_ oid: String) async throws {
        try crossing(.promoteCommitBuilt)
        if let ref = promotion.commitRef {
            try await GitStashLedger(git: git).pin(oid, as: ref, in: promotion.repoRoot)
        }
        try lease.update {
            $0.promotion?.commitOID = oid
            $0.promotion?.step = .committed
            $0.resultOID = oid
        }
        try crossing(.promoteCommitted)
    }

    /// Publish the recorded commit onto `base` — compare-and-swap, or a coordinated fast-forward
    /// of the checkout that holds `base` — and return it. Throws, having changed nothing the
    /// repository cannot show, when the premises moved; the conclusion reads the truth back.
    @discardableResult
    public func publish() async throws -> String {
        let p = promotion
        guard p.flavor != .branch, let commit = p.commitOID else {
            throw GitPromotionError.publishFailed("no promotion commit to publish")
        }
        let root = p.repoRoot
        try lease.update {
            $0.promotion?.step = .publishIntent
            $0.phase = .integrating
        }
        try crossing(.promotePublishIntent)

        let tipNow = try await GitPromotionSafety.resolveCommit(p.baseRef, in: root, git: git)
        guard tipNow == p.baseOID else {
            throw GitPromotionError.baseMoved(
                base: base, expected: p.baseOID, actual: tipNow ?? "(missing)")
        }
        let listed = try await GitPromotionSafety.worktrees(in: root, git: git)
        let held = GitPromotionSafety.holders(of: p.baseRef, in: listed)
        if let holderPath = p.holderPath {
            guard held.count == 1, GitOperationSafety.canonicalPath(held[0].path) == holderPath else {
                throw GitPromotionError.holderChanged(
                    "\(holderPath) no longer holds \(base) alone (now: \(held.map(\.path).joined(separator: ", ")))")
            }
            try await GitPromotionSafety.requireHolderReady(
                held[0], base: base, baseOID: p.baseOID, git: git)
            let merge = try await git.run(["merge", "--ff-only", commit], in: held[0].path)
            guard merge.ok else {
                if let files = GitPromotionSafety.untrackedOverwritten(in: merge.stderr) {
                    throw GitPromotionError.untrackedWouldBeOverwritten(holder: holderPath, files: files)
                }
                throw GitPromotionError.publishFailed(
                    (merge.stderr + merge.stdout).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } else {
            guard held.isEmpty else {
                throw GitPromotionError.holderChanged(
                    "\(base) was checked out at \(held.map(\.path).joined(separator: ", ")) after the promotion began")
            }
            let update = try await git.run(
                ["update-ref", "-m", "nucleic promote", p.baseRef, commit, p.baseOID], in: root)
            guard update.ok else {
                throw GitPromotionError.publishFailed(
                    update.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        try crossing(.promotePublished)
        try lease.update { $0.promotion?.step = .published }
        return commit
    }

    /// Conclude from what the repository shows now (the same code recovery runs), then release
    /// ownership. Returns the record's final phase. A non-crash failure leaves the record for the
    /// next launch's recovery.
    @discardableResult
    public func finish() async throws -> GitOperationRecord.Phase {
        do {
            try await GitPromotionReconciler(git: git).conclude(lease)
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            lease.abandon()
            throw error
        }
        let phase = lease.record.phase
        lease.finish()
        return phase
    }

    /// Run `body` in the private worktree; the transaction is concluded however it ends. A
    /// simulated crash propagates without concluding (as a kill would).
    public func run<T: Sendable>(
        _ body: @Sendable (GitPromotionTransaction) async throws -> T
    ) async throws -> T {
        let result: T
        do { result = try await body(self) } catch let crash as GitOperationSimulatedCrash {
            throw crash
        } catch {
            _ = try? await finish()
            throw error
        }
        do { try await finish() } catch let crash as GitOperationSimulatedCrash {
            throw crash
        } catch {
            // The result stands; the record stays for recovery to finish.
        }
        return result
    }
}

// MARK: - The reconciler

/// Settles `promote` records — interrupted or finished promotions (D9). It is both the tail of a
/// promotion that ran to the end and the launch recovery of one that was killed.
///
/// From what the repository shows, it decides whether the promotion commit was published (the
/// base ref contains it) or not, removes the promotion's own private worktree, and releases its
/// pins. Anything it cannot prove — a published commit that left `base`, a holder checkout that
/// may be half-updated, a recovery ref that changed — becomes `needsAttention`, with the pins and
/// the worktree kept. It never moves a ref, merges, resets, or touches a checkout it did not
/// create; recovery never re-runs the publication (the work is re-derivable from the trunk).
public struct GitPromotionReconciler: Sendable {
    let git: GitRunner
    var stashes: GitStashLedger { GitStashLedger(git: git) }

    public init(git: GitRunner) { self.git = git }

    /// Settle every unowned `promote` record in `journal`. Other kinds and entries that do not
    /// decode are not this reconciler's; only a directory that cannot be listed is reported.
    public func settleAll(in journal: GitOperationJournal) async -> [GitOperationReconciler.Settlement] {
        let entries: [GitOperationJournal.Entry]
        do { entries = try journal.entries() } catch {
            return [.unreadable(path: journal.directory, reason: "\(error)")]
        }
        var out: [GitOperationReconciler.Settlement] = []
        for case .record(let listed) in entries where listed.kind == GitOperationRecord.promoteKind {
            let lease: GitOperationLease?
            do { lease = try journal.claim(listed.operationID) } catch {
                out.append(.unreadable(path: journal.recordPath(listed.operationID), reason: "\(error)"))
                continue
            }
            guard let lease else {
                if FileManager.default.fileExists(atPath: journal.recordPath(listed.operationID)) {
                    out.append(.ownedElsewhere(listed))
                }
                continue
            }
            do { out.append(try await settle(lease)) } catch {
                out.append(.deferred(lease.record, "\(error)"))
            }
        }
        return out
    }

    /// Drive one owned record as far as the repository proves, then release it. Throws only
    /// ``GitOperationSimulatedCrash`` (after abandoning the lease, as death would).
    public func settle(_ lease: GitOperationLease) async throws -> GitOperationReconciler.Settlement {
        guard lease.isHeld else { return .deferred(lease.record, "lease already released") }
        guard lease.record.kind == GitOperationRecord.promoteKind else {
            lease.abandon()
            return .foreign(lease.record)
        }
        do {
            if lease.record.phase != .completed, lease.record.phase != .needsAttention {
                try await conclude(lease)
            }
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            let record = lease.record
            lease.abandon()
            return .deferred(record, "\(error)")
        }
        let record = lease.record
        lease.finish()
        return record.phase == .completed ? .completed(record) : .needsAttention(record)
    }

    /// Bring a promotion record to a terminal phase from what the repository shows now.
    public func conclude(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let p = record.promotion else {
            try attention(lease, "promote record without promotion state")
            return
        }
        let cwd = FileManager.default.fileExists(atPath: p.repoRoot) ? p.repoRoot : record.commonDir
        var published = false

        if p.flavor != .branch, p.step >= .publishIntent, let commit = p.commitOID {
            let tip = try await GitPromotionSafety.resolveCommit(p.baseRef, in: cwd, git: git)
            let contains: Bool
            if let tip { contains = try await GitPromotionSafety.isAncestor(commit, of: tip, in: cwd, git: git) }
            else { contains = false }
            if contains {
                published = true
            } else if p.step >= .published {
                try attention(lease, "the published promotion commit \(commit) is no longer in "
                    + "\(p.baseRef); it stays pinned")
                return
            } else if let holder = p.holderPath, FileManager.default.fileExists(atPath: holder) {
                // The ref did not move, but the holder's fast-forward may have begun updating its
                // tree: tracked changes there cannot be told from the user's own, so leave them.
                let dirty = await GitPromotionSafety.trackedChanges(in: holder, git: git)
                if dirty == nil || !(dirty!.isEmpty) {
                    try attention(lease, "the checkout \(holder) holding \(p.baseRef) may be "
                        + "half-updated by an interrupted fast-forward; nothing was changed")
                    return
                }
            }
        }

        // A pin another recovery or the user changed is evidence, not ours to release.
        for pin in p.pins {
            let current = try await git.run(["rev-parse", "--verify", "--quiet", pin.ref], in: cwd)
            if current.ok,
               current.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != pin.oid {
                try attention(lease, "recovery ref \(pin.ref) no longer points at \(pin.oid)")
                return
            }
        }

        try lease.update { $0.promotion?.cleanupStarted = true }
        try lease.checkpoint(.promoteCleanup)
        let note = await removeWorkspace(p, commonDir: record.commonDir, cwd: cwd)
        try lease.checkpoint(.promoteWorkspaceRemoved)
        for pin in p.pins { try await stashes.unpin(pin.ref, expecting: pin.oid, in: cwd) }
        try lease.checkpoint(.promoteConcluded)
        try lease.update {
            $0.phase = .completed
            $0.outcome = (p.flavor == .branch ? p.commitOID != nil : published) ? .clean : .notApplied
            if let note { $0.promotion?.note = note }
        }
    }

    /// Remove the promotion's private worktree and nothing else: the path must be
    /// `<parent>/promotions/<this operation's id>`. A missing directory removes only the
    /// registration that names it. Returns a note when something was left behind.
    private func removeWorkspace(
        _ p: GitOperationRecord.PromotionState, commonDir: String, cwd: String
    ) async -> String? {
        let path = p.workspacePath
        let fm = FileManager.default
        let components = (path as NSString).pathComponents
        guard let opID = components.last, opID.hasPrefix("gop-"),
              components.count >= 2, components[components.count - 2] == "promotions"
        else { return "refused to remove \(path): not a promotion workspace" }
        if fm.fileExists(atPath: path) {
            let removed = try? await git.run(["worktree", "remove", "--force", path], in: cwd)
            if fm.fileExists(atPath: path) {
                // Not a valid worktree any more (its `.git` is gone, or git refused): the
                // directory is named for this operation and holds only what it built.
                if removed?.ok != true { try? fm.removeItem(atPath: path) }
            }
        }
        // The registration of a directory that is gone (or just removed by hand).
        if !fm.fileExists(atPath: path),
           let admin = try? GitOperationSafety.registeredAdminDirectory(forWorktree: path, commonDir: commonDir) {
            try? fm.removeItem(atPath: admin)
        }
        return fm.fileExists(atPath: path) ? "the promotion worktree \(path) could not be removed" : nil
    }

    private func attention(_ lease: GitOperationLease, _ reason: String) throws {
        try lease.update {
            $0.attention = .init(reason: reason, phase: $0.phase)
            $0.phase = .needsAttention
        }
    }
}
