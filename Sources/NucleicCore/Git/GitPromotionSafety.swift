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
    /// An unresolved promotion (or other operation) on the same ref or checkout. Round 6e (C-8): `unreadable` counts the
    /// journal entries that could not be read or failed the checks; they are never named.
    case pendingRecovery(operationIDs: [String], ref: String, unreadable: Int = 0)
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
        case .pendingRecovery(let ops, let ref, let unreadable):
            return "refusing to promote onto \(ref): "
                + GitOperationJournalError.pendingRecoveryText(operationIDs: ops, checkout: nil, unreadable: unreadable)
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
    ///
    /// Round 6e (review B10): `--porcelain -z` (git 2.36 and later; the landing's floor is 2.39), read as bytes and cut
    /// at NUL (``parseWorktreesZ(_:)``): a registered worktree whose path holds a line feed (APFS allows it, and an agent
    /// registers worktrees in the common directory) can no longer forge a `branch` line for another record and so choose
    /// where a ship merges or which checkout a promotion fast-forwards. A record that does not have exactly the expected
    /// fields, or a path that is not UTF-8, refuses the whole listing (`worktreesUnreadable`).
    public static func worktrees(in cwd: String, git: GitRunner) async throws -> [WorktreeEntry] {
        let result: GitNameList.RawResult
        do { result = try await GitNameList.runRaw(git: git, ["worktree", "list", "--porcelain", "-z"], in: cwd) } catch {
            throw GitPromotionError.worktreesUnreadable("\(error)")
        }
        guard result.ok else {
            throw GitPromotionError.worktreesUnreadable(
                result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let entries = parseWorktreesZ(result.stdout) else {
            throw GitPromotionError.worktreesUnreadable("a record of the list is not in the form git writes")
        }
        return entries
    }

    /// The records of `git worktree list --porcelain -z`: per worktree NUL-ended attribute pieces `worktree <path>`,
    /// then `HEAD <oid>` and at most one of `branch <ref>` or `detached` (or `bare` alone, without `HEAD`), optionally
    /// `locked[ <reason>]` and `prunable[ <reason>]`, each at most once, then an empty piece. Round 6f (review RB, RB-4):
    /// a record with `HEAD` and neither `branch` nor `detached` is accepted: git writes exactly that for a worktree whose
    /// HEAD names nothing it can describe (an agent can plant a garbage `HEAD` in an admin entry, and one such record must
    /// not make every ship, promotion and relocation refuse the whole listing); such an entry has `branch == nil`, so it
    /// holds no branch. Nil when any record breaks the form (an unknown or repeated attribute, a missing `HEAD`, both
    /// `branch` and `detached`, a `branch` outside `refs/`, a record not ended) or a path or ref is not UTF-8: the caller
    /// refuses the listing.
    static func parseWorktreesZ(_ bytes: [UInt8]) -> [WorktreeEntry]? {
        var entries: [WorktreeEntry] = []
        var current: WorktreeEntry?
        var seen: Set<String> = []
        func value(_ piece: [UInt8], after prefix: String) -> String? {
            let head = Array(prefix.utf8)
            guard piece.count > head.count, piece.starts(with: head) else { return nil }
            return HostPathBytes.validUTF8(piece.dropFirst(head.count))
        }
        func complete(_ entry: WorktreeEntry) -> Bool {
            if entry.isBare { return entry.head == nil && entry.branch == nil && !seen.contains("detached") }
            return entry.head != nil && !(entry.branch != nil && seen.contains("detached"))
        }
        for piece in HostPathBytes.splitAtNUL(bytes) {
            if piece.isEmpty {
                guard let entry = current, complete(entry) else { return nil }
                entries.append(entry)
                current = nil
                seen = []
                continue
            }
            if current == nil {
                guard let path = value(piece, after: "worktree "), path.utf8.first == HostPathBytes.slash else { return nil }
                current = WorktreeEntry(path: path)
                continue
            }
            let name = String(decoding: piece.prefix(while: { $0 != 0x20 }), as: UTF8.self)
            guard seen.insert(name).inserted else { return nil }
            switch name {
            case "HEAD":
                guard let id = value(piece, after: "HEAD "),
                      id.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }),
                      id.utf8.count == 40 || id.utf8.count == 64
                else { return nil }
                current?.head = id
            case "branch":
                guard let ref = value(piece, after: "branch "), ref.utf8.starts(with: "refs/".utf8) else { return nil }
                current?.branch = ref
            case "detached":
                guard piece.count == "detached".utf8.count else { return nil }
            case "bare":
                guard piece.count == "bare".utf8.count else { return nil }
                current?.isBare = true
            case "locked":
                current?.isLocked = true
            case "prunable":
                current?.isPrunable = true
            default:
                return nil
            }
        }
        // Every record ends with an empty piece; one left open is not the form git writes.
        return current == nil ? entries : nil
    }

    /// The records of `git worktree list --porcelain` (the line form): blank-line separated blocks of
    /// `worktree <path>`, `HEAD <oid>`, `branch <ref>` | `detached` | `bare`, `locked`, `prunable`. Round 6e: no longer
    /// used by the app (``parseWorktreesZ(_:)``): a path holding a line feed makes this form ambiguous.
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
    /// detached, but the operation will move the branch when it finishes). A worktree without a
    /// `.git`, or without these files, holds nothing.
    ///
    /// Every file is read by descriptor (H3, fifth delta review, section 3), at most
    /// `GitOperationSafety.stateLineLimit` bytes, never through a link and never blocking on a
    /// FIFO. One that exists but cannot be read so (`.git` itself, or a state file: a link, a FIFO,
    /// over-long, not UTF-8) counts as a holder: the promotion then refuses (more than one holder,
    /// a holder that is not ready, or a holder that changed) rather than move a branch a rebase or
    /// bisect may be working on. An agent gains nothing by it that a real `head-name` naming the
    /// branch would not give it.
    static func holders(of ref: String, in entries: [WorktreeEntry]) -> [WorktreeEntry] {
        // By bytes (round 6d, review 10): the prefix, the cut and every comparison below.
        let prefix = Array("refs/heads/".utf8)
        let short = Array(ref.utf8).starts(with: prefix)
            ? (HostPathBytes.validUTF8(Array(ref.utf8).dropFirst(prefix.count)) ?? ref) : ref
        return entries.filter { entry in
            if HostPathBytes.same(entry.branch, ref) { return true }
            guard entry.branch == nil, !entry.isBare, !entry.isPrunable else { return false }
            let gitDir: String
            switch GitOperationSafety.worktreeGitDirectory(entry.path) {
            case .absent: return false
            case .unreadable: return true
            case .found(let found): gitDir = found
            }
            let markers = [("rebase-merge/head-name", ref), ("rebase-apply/head-name", ref), ("BISECT_START", short)]
            for (name, wanted) in markers {
                let read = GitOperationSafety.readStateFile(
                    name, below: gitDir, limit: GitOperationSafety.stateLineLimit)
                switch read {
                case .absent:
                    continue
                case .unreadable:
                    return true
                case .content:
                    guard let text = read.trimmedText else { return true }
                    if HostPathBytes.same(text, wanted) { return true }
                }
            }
            return false
        }
    }

    /// `ref`'s commit; nil only for a clean "no such ref" (exit 1), any other failure throws.
    static func resolveCommit(_ ref: String, in cwd: String, git: GitRunner) async throws -> String? {
        let result = try await git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], in: cwd)
        if result.ok { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard result.status == 1 else {
            throw GitError.commandFailed(
                command: "git rev-parse \(ref)", status: result.status, stderr: result.stderr)
        }
        return nil
    }

    static func isAncestor(_ oid: String, of ref: String, in cwd: String, git: GitRunner) async throws -> Bool {
        let result = try await git.run(["merge-base", "--is-ancestor", "--end-of-options", oid, ref], in: cwd)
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
        // Round 6e (C-8): entries that could not be read or failed the checks are counted, never named (their file
        // names are an agent's choice). The settlement reports records whose claim failed (and a folder it could not
        // list, which the listing below then throws for); the listing reports entries that do not decode or fail the
        // checks: different entries, so the two counts add up.
        var unreadableSettled = 0
        var unreadableListed = 0
        for settlement in await GitPromotionReconciler(git: git).settleAll(in: journal) {
            switch settlement {
            case .unreadable, .newerBuild:
                unreadableSettled += 1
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
            case .unreadable, .newerBuild:
                unreadableListed += 1
            case .record(let record):
                if blocksPromotion(record, serialRef: serialRef, checkoutPath: checkoutPath) {
                    pending.append(record.operationID)
                }
            }
        }
        let unreadable = unreadableSettled + unreadableListed
        guard pending.isEmpty, unreadable == 0 else {
            throw GitPromotionError.pendingRecovery(
                operationIDs: Array(Set(pending)).sorted(), ref: serialRef, unreadable: unreadable)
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
        /// Worktrees of older builds that may still hold `branchName` checked out. One is probed
        /// first and removed with `--force` only when its checkout is settled (no operation in
        /// progress) and clean, before the branch is cut again; otherwise the promotion refuses.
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
                // A tree of an older build parked on the branch: adopt it only if it is clean.
                // Host-git plan 3.12.4 (H3-D90): no `worktree remove` without `--force` (its own
                // check starts a child `git status` that reads the calling git directory's profile),
                // so the app checks the tree itself and forces only one that is settled and clean.
                // Review 5 (section G) judged this call correct as it is: the path is one the app's own legacy list
                // names, git validates that the folder's `.git` points back at its registration before it removes
                // anything, and an agent that swaps the tree between probe and removal can only change which of its
                // own checkouts is deleted (it cannot make the pointer valid for a folder outside its roots).
                let canonical = GitOperationSafety.canonicalPath(held.path)
                guard request.legacyWorkspaces.contains(where: {
                    HostPathBytes.same(GitOperationSafety.canonicalPath($0), canonical)
                }) else { throw GitPromotionError.branchCheckedOut(branch: name, path: canonical) }
                let checked = await GitOperationSafety.probe(held.path, git: git)
                // Round 6e (worker E-fd, section 6.3): the removal goes through descriptors
                // (`WorktreeFolders.removeWorktree`), never `git worktree remove`, which deletes by path.
                guard checked.isSettled, checked.isClean,
                      (try? await WorktreeFolders.removeWorktree(git: git, root: root, path: held.path))?.ok == true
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
        // Delta review 9 F1 (round 6d): `<repo>/.nucleic/promotions` is reached without a link below an agent-writable
        // root (or the private worktree would be created wherever the link points), and its missing folders are made
        // without following one; otherwise M29, before anything is journaled. Round 6e (review B8): with the promotion's
        // own text (`.promotion`), not the chat-worktree one.
        do {
            try WorktreeFolders.prepare(request.workspaceParent)
        } catch HostGitRefusal.linkedFolder {
            throw HostGitRefusal.linkedFolder(.promotion)
        }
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
            // Round 6e (worker E-fd, section 6.2): the private worktree's folder is made by the app inside the held
            // `<repo>/.nucleic/promotions` and git is started in it by descriptor (`WorktreeFolders.addWorktree`). The
            // helper is given the LEXICAL path (the configured spelling, which its walk judges); the journal keeps
            // `workspace`. A linked folder keeps the promotion's own text.
            let lexicalWorkspace = (request.workspaceParent as NSString).appendingPathComponent(opID)
            let add: GitCommandResult
            do {
                if request.flavor == .branch, let name = request.branchName {
                    add = try await WorktreeFolders.addWorktree(
                        git: git, root: root, path: lexicalWorkspace, options: ["-B", name], commitish: [baseOID])
                } else {
                    add = try await WorktreeFolders.addWorktree(
                        git: git, root: root, path: lexicalWorkspace, options: ["--detach"], commitish: [baseOID])
                }
            } catch HostGitRefusal.linkedFolder {
                throw HostGitRefusal.linkedFolder(.promotion)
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
        // Round 6i (X6h-3; H3-D178): one line per commit of the range; an honest promotion branch holds a handful of commits
        // (3,000 trailers are 18 KB), so 4 MiB is the maximum read. Past it the call is refused (`outputTooLarge`): the
        // check fails closed, it refuses the promotion and never reports a cut list as "only promotion commits".
        let log = try await git.checked(
            ["log", "--format=%H%x09%(trailers:key=Nucleic-Promote,valueonly,separator=%x2C)",
             "--end-of-options", "\(baseOID)..\(tip)"], in: root, outputLimit: 4 << 20)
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
    /// Round 6e (review B1): what the private worktree's HEAD must be when the promotion commits there, from the app's
    /// own record of this transaction (never from the worktree's HEAD): the promotion branch for a `branch` promotion
    /// (made with `worktree add -B <name>`), a detached HEAD otherwise (`worktree add --detach`).
    var expectedHead: HostGitPlumbingCommit.ExpectedHead {
        if promotion.flavor == .branch, let name = promotion.branchName { return .branch(name) }
        return .detached
    }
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
            guard held.count == 1, HostPathBytes.same(GitOperationSafety.canonicalPath(held[0].path), holderPath) else {
                throw GitPromotionError.holderChanged(
                    "\(holderPath) no longer holds \(base) alone (now: \(held.map(\.path).joined(separator: ", ")))")
            }
            try await GitPromotionSafety.requireHolderReady(
                held[0], base: base, baseOID: p.baseOID, git: git)
            // Round 6f (review RB, RB-2; H3-D131): the holder's HEAD is read again right before the porcelain
            // fast-forward, which follows HEAD: it must still name the base branch the promotion recorded. A throw here is
            // like the holder check just above (nothing changed; the conclusion reads the truth back).
            HostGitPlumbingCommit.porcelainSiteReached("publish", workTree: held[0].path)  // tests only (seam)
            try await HostGitPlumbingCommit.requireExpectedHead(
                git: git, workTree: held[0].path, expecting: .branch(base), occasion: .promote)
            HostGitPlumbingCommit.porcelainCheckPassed("publish", workTree: held[0].path)  // tests only (seam)
            let merge = try await git.run(["merge", "--ff-only", "--end-of-options", commit], in: held[0].path)
            guard merge.ok else {
                if let files = GitPromotionSafety.untrackedOverwritten(in: merge.stderr) {
                    throw GitPromotionError.untrackedWouldBeOverwritten(holder: holderPath, files: files)
                }
                throw GitPromotionError.publishFailed(
                    (merge.stderr + merge.stdout).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            // Round 6g (review RD, RD6f-4; H3-D143): after the fast-forward git reported done, the base branch must be
            // exactly the promotion commit and the holder's HEAD must still name it. Otherwise git may have moved another
            // branch: the record says so (`.needsAttention`, which `finish()` keeps rather than concluding), M17c is
            // posted, and the refusal is thrown (the promotion reports a failure). Nothing is undone.
            do {
                // Round 6h (Z6g-19): journaled (the record below stays in the recovery list), so M17c says so.
                _ = try await HostGitPlumbingCommit.requireExpectedOutcome(
                    git: git, workTree: held[0].path, expecting: .branch(base), occasion: .promote,
                    rule: .equals(commit), journaled: true)
            } catch let refusal as HostGitUnexpectedHead {
                try? lease.update {
                    $0.attention = .init(reason: HostGitUnexpectedHead.attentionReason, phase: $0.phase)
                    $0.phase = .needsAttention
                }
                throw refusal
            }
        } else {
            guard held.isEmpty else {
                throw GitPromotionError.holderChanged(
                    "\(base) was checked out at \(held.map(\.path).joined(separator: ", ")) after the promotion began")
            }
            let update = try await git.run(
                ["update-ref", "--no-deref", "-m", "nucleic promote", "--end-of-options", p.baseRef, commit, p.baseOID],
                in: root)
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
    /// Round 6g (review RD, RD6f-4): a record already in `.needsAttention` (the publication's outcome check refused) is not
    /// concluded again, as `GitPromotionReconciler.settle` already rules: it stays, with its pins and worktree, for the user.
    @discardableResult
    public func finish() async throws -> GitOperationRecord.Phase {
        do {
            if lease.record.phase != .needsAttention { try await GitPromotionReconciler(git: git).conclude(lease) }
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
                out.append(.failedClaim(error, path: journal.recordPath(listed.operationID)))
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
            let current = try await git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", pin.ref], in: cwd)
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
        // Cut and compared by bytes (round 6d, review 10: NSString's `pathComponents` cuts at grapheme clusters on Linux);
        // the last component must be an operation id (`GitOperationRecordCheck.isOperationID`: ASCII, one component).
        let opID = HostPathBytes.lastComponent(path)
        guard GitOperationRecordCheck.isOperationID(opID), let parent = HostPathBytes.parent(path),
              HostPathBytes.same(HostPathBytes.lastComponent(parent), "promotions")
        else { return "refused to remove \(path): not a promotion workspace" }
        /// Removes `gop-<id>` relative to a descriptor of its parent; a parent that is not reached link-free, or any
        /// failure, leaves the folder (the note below then says so).
        func removeFolder() {
            guard let walked = HostGitLocationResolver.linkFreePath(parent, trust: HostGitTrust.current),
                  let directory = try? HostGitDescriptorFiles.openDirectory(walked, expected: nil)
            else { return }
            defer { HostGitDescriptorFiles.close(directory) }
            try? HostGitDescriptorFiles.removeTree(named: opID, in: directory)
        }
        if fm.fileExists(atPath: path) {
            // Round 6e (worker E-fd, section 6.4): through descriptors, never `git worktree remove` (which deletes by
            // path); `removeFolder()` below stays the fallback.
            let removed = try? await WorktreeFolders.removeWorktree(git: git, root: cwd, path: path)
            if fm.fileExists(atPath: path) {
                // Not a valid worktree any more (its `.git` is gone, or git refused): the
                // directory is named for this operation and holds only what it built.
                // Review 5 (section G, N9): not by path. The parent `<repo>/.nucleic/promotions` is reached by a walk
                // that refuses a link below an agent-writable root and opened `O_NOFOLLOW`; `gop-<id>` is then removed
                // relative to that descriptor (a link there goes as a link, a folder is emptied by descriptors).
                if removed?.ok != true { removeFolder() }
            }
        }
        // The registration of a directory that is gone (or just removed by hand). Host-git plan
        // 3.12.4 (H3-D70): never by path, since the match reads `gitdir` back-links an agent can
        // write; only the matched entry's name is kept, and that entry of `<C>/worktrees` (the
        // location rule's common directory) is removed relative to descriptors, never through a link.
        if !fm.fileExists(atPath: path),
           let admin = try? GitOperationSafety.registeredAdminDirectory(forWorktree: path, commonDir: commonDir),
           case .success(.some(let location)) = HostGitLocationResolver.resolve(
               cwd: cwd, args: ["worktree", "remove", "--force", path], callerEnvironment: [:],
               trust: HostGitTrust.current)
        {
            try? HostGitWorktreeAdmin.removeAdminDirectory(
                location: location, named: (admin as NSString).lastPathComponent,
                dataRoot: NucleicPaths.dataRoot)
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
