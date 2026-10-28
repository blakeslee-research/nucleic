import Foundation
#if canImport(os)
import os
#endif

/// Something an interrupted Git operation left that only the user can decide
/// (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` D8). Everything recovery could prove was finished
/// automatically; these are the rest.
public struct GitRecoveryItem: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// Recovery could not prove what happened; the checkouts involved stay blocked.
        case needsDecision
        /// The set-aside changes are safe in a stash (entry and recovery ref) but were not
        /// restored, because restoring them would conflict or could not be verified.
        case stashRetained
        /// A journal file this build cannot read (damaged, or written by a newer build).
        case journalUnreadable
        /// A worktree reclaim deleted a branch whose commits no other branch holds (D12). The tip
        /// is kept under `recoveryRef` (and `headRef`); `tipOID` is what restoring the branch
        /// recreates. See ``AppStore/restoreReclaimedBranch(_:)``.
        case branchRetained
    }

    /// The operation ID, or the journal file's path when it is unreadable.
    public var id: String
    public var kind: Kind
    /// The repository's common Git directory.
    public var repository: String
    public var checkoutPath: String?
    public var targetRef: String?
    public var sourceBranch: String?
    public var summary: String
    public var stashOID: String?
    public var recoveryRef: String?
    /// Worktree reclaim items (D12): the commit a restored branch is recreated at, and the
    /// recovery ref pinning the worktree's head when it differs from the branch tip.
    public var tipOID: String? = nil
    public var headRef: String? = nil
}

/// The once-per-launch Git recovery pass's result, kept on the store for the UI.
public struct GitRecoveryState: Sendable, Equatable {
    public var items: [GitRecoveryItem] = []
    /// Operations this launch finished or rolled back automatically.
    public var recovered: [String] = []
    var launchPassStarted = false

    public init() {}
}

/// The store-independent half of launch recovery, so tests run it without an `AppStore`.
enum GitRecoveryScanner {
    struct Result: Sendable {
        var items: [GitRecoveryItem] = []
        var recovered: [String] = []
    }

    /// Settle every interrupted operation in the repositories containing `roots`, each
    /// repository once however many projects share it.
    static func scan(repositories roots: [String], git: GitRunner) async -> Result {
        var result = Result()
        var seen = Set<String>()
        let reconciler = GitOperationReconciler(git: git)
        for root in roots {
            guard FileManager.default.fileExists(atPath: root),
                  let identity = await GitOperationSafety.identity(of: root, git: git),
                  seen.insert(identity.commonDir).inserted
            else { continue }
            let journal = GitOperationJournal(commonDir: identity.commonDir)
            // Cheap skip for the common case: no journal directory, nothing was interrupted.
            guard FileManager.default.fileExists(atPath: journal.directory) else { continue }
            for settlement in await reconciler.reconcileAll(in: journal) {
                if case .completed(let record) = settlement {
                    result.recovered.append(record.operationID)
                }
                if let item = item(for: settlement, repository: identity.commonDir) {
                    result.items.append(item)
                }
            }
            // Worktree reclaims (D12) are a separate kind the integration reconciler leaves alone.
            // An unreadable journal directory was already reported above.
            for settlement in await GitReclaimReconciler(git: git).settleAll(in: journal) {
                if case .completed(let record) = settlement {
                    result.recovered.append(record.operationID)
                }
                if let item = item(for: settlement, repository: identity.commonDir),
                   !result.items.contains(where: { $0.id == item.id }) {
                    result.items.append(item)
                }
            }
            // So are nvrsion promotions (D9): a private worktree and pins to clean up, or a
            // publication whose outcome needs the user.
            for settlement in await GitPromotionReconciler(git: git).settleAll(in: journal) {
                if case .completed(let record) = settlement {
                    result.recovered.append(record.operationID)
                }
                if let item = item(for: settlement, repository: identity.commonDir),
                   !result.items.contains(where: { $0.id == item.id }) {
                    result.items.append(item)
                }
            }
        }
        return result
    }

    /// The recovery item for one settled `reclaim` record.
    static func reclaimItem(
        for settlement: GitOperationReconciler.Settlement, repository: String
    ) -> GitRecoveryItem? {
        guard let record = settlement.record, let rc = record.reclaim,
              record.acknowledgedAt == nil
        else { return nil }
        let kind: GitRecoveryItem.Kind
        let summary: String
        switch settlement {
        case .retained:
            kind = .branchRetained
            summary = "Branch \(rc.branch) was deleted by a worktree cleanup but held commits no "
                + "other branch has. Its tip \(rc.branchTipFinal ?? rc.branchTip ?? "?") is kept "
                + "under \(rc.tipRef ?? "a recovery ref"); restore the branch or release the ref."
        case .needsAttention:
            kind = .needsDecision
            summary = "Cleaning up the worktree of branch \(rc.branch) was interrupted and needs a "
                + "decision: \(record.attention?.reason ?? "its outcome is unknown")."
        case .deferred(_, let why):
            kind = .needsDecision
            summary = "Recovering the interrupted cleanup of the worktree of branch \(rc.branch) "
                + "failed (\(why)); it is retried on the next launch."
        default:
            return nil
        }
        return GitRecoveryItem(
            id: record.operationID, kind: kind, repository: repository, checkoutPath: rc.worktreePath,
            targetRef: record.target.ref, sourceBranch: rc.branch, summary: summary, stashOID: nil,
            recoveryRef: rc.tipRef, tipOID: rc.branchTipFinal ?? rc.branchTip,
            headRef: rc.headRef)
    }

    /// The recovery item for one settled `promote` record (D9). Only the unproven cases need the
    /// user; the rest were finished (or rolled back) by the reconciler.
    static func promotionItem(
        for settlement: GitOperationReconciler.Settlement, repository: String
    ) -> GitRecoveryItem? {
        guard let record = settlement.record, let p = record.promotion,
              record.acknowledgedAt == nil
        else { return nil }
        let summary: String
        switch settlement {
        case .needsAttention:
            summary = "Promoting work onto \(p.baseRef) was interrupted and needs a decision: "
                + "\(record.attention?.reason ?? "its outcome is unknown"). Further promotions onto "
                + "it wait until this is acknowledged."
        case .deferred(_, let why):
            summary = "Recovering the interrupted promotion onto \(p.baseRef) failed (\(why)); "
                + "it is retried on the next launch."
        default:
            return nil
        }
        return GitRecoveryItem(
            id: record.operationID, kind: .needsDecision, repository: repository,
            checkoutPath: p.holderPath ?? p.workspacePath, targetRef: p.baseRef,
            sourceBranch: record.source.branch, summary: summary, stashOID: nil,
            recoveryRef: p.commitRef ?? p.priorTipRef, tipOID: p.commitOID)
    }

    static func item(
        for settlement: GitOperationReconciler.Settlement, repository: String
    ) -> GitRecoveryItem? {
        if settlement.record?.kind == GitOperationRecord.reclaimKind {
            return reclaimItem(for: settlement, repository: repository)
        }
        if settlement.record?.kind == GitOperationRecord.promoteKind {
            return promotionItem(for: settlement, repository: repository)
        }
        func make(_ record: GitOperationRecord, _ kind: GitRecoveryItem.Kind, _ summary: String)
            -> GitRecoveryItem?
        {
            guard record.acknowledgedAt == nil else { return nil }
            return GitRecoveryItem(
                id: record.operationID, kind: kind, repository: repository,
                checkoutPath: record.target.checkout.worktreePath, targetRef: record.target.ref,
                sourceBranch: record.source.branch, summary: summary, stashOID: record.stash?.oid,
                recoveryRef: record.stash?.recoveryRef)
        }
        switch settlement {
        case .completed, .ownedElsewhere, .foreign:
            return nil
        case .retained(let record):
            let why = record.stash?.retainedReason ?? "it could not be restored automatically"
            return make(record, .stashRetained,
                "Uncommitted changes set aside before merging \(record.source.branch) into "
                    + "\(record.target.ref) are kept in stash \(record.stash?.oid ?? "?"): \(why).")
        case .needsAttention(let record):
            return make(record, .needsDecision,
                "Merging \(record.source.branch) into \(record.target.ref) was interrupted and "
                    + "needs a decision: \(record.attention?.reason ?? "its outcome is unknown").")
        case .deferred(let record, let why):
            return make(record, .needsDecision,
                "Recovering the interrupted merge of \(record.source.branch) into "
                    + "\(record.target.ref) failed (\(why)); it is retried on the next ship.")
        case .unreadable(let path, let reason):
            return GitRecoveryItem(
                id: path, kind: .journalUnreadable, repository: repository, checkoutPath: nil,
                targetRef: nil, sourceBranch: nil,
                summary: "A Git operation journal could not be read (\(reason)); "
                    + "operations on this repository wait until it is resolved.",
                stashOID: nil, recoveryRef: nil)
        }
    }
}

extension AppStore {
    #if canImport(os)
    nonisolated private static let gitRecoveryLog = Logger(subsystem: "com.nucleic", category: "git-recovery")
    #endif

    nonisolated static func noteGitRecovery(_ line: String) {
        #if canImport(os)
        gitRecoveryLog.notice("\(line, privacy: .public)")
        #else
        NSLog("%@", line)
        #endif
    }

    /// Launch recovery for interrupted Git operations (autoship integrations and their stashes).
    /// Enumerates every project's repository from the database — not from hydrated sessions,
    /// whose loading it neither waits for nor depends on — and settles each journal: proven
    /// steps finish, everything else becomes a ``GitRecoveryItem``. Once per process.
    func recoverInterruptedGitOperations() async {
        guard !gitRecovery.launchPassStarted else { return }
        gitRecovery.launchPassStarted = true
        let projects: [Project]
        do {
            projects = try await database.loadProjects()
        } catch {
            Self.noteGitRecovery("Git recovery could not load projects (\(error)); "
                + "interrupted operations are settled when their repository next ships")
            return
        }
        let roots = projects.map(\.rootPath)
        let result = await Task.detached(priority: .utility) {
            await GitRecoveryScanner.scan(repositories: roots, git: GitRunner())
        }.value
        gitRecovery.items = result.items
        gitRecovery.recovered = result.recovered
        for id in result.recovered {
            Self.noteGitRecovery("Git recovery finished interrupted operation \(id)")
        }
        for item in result.items {
            Self.noteGitRecovery("Git recovery needs the user: \(item.id) [\(item.kind.rawValue)] \(item.summary)")
        }
    }

    /// The user has seen a recovery item and dealt with it. The journal record stays as evidence
    /// (and a retained stash keeps its entry and recovery ref); it just stops blocking and stops
    /// being shown. Nothing in the repository is changed.
    public func acknowledgeGitRecoveryItem(_ id: String) async {
        guard let item = gitRecovery.items.first(where: { $0.id == id }) else { return }
        if item.kind != .journalUnreadable {
            let journal = GitOperationJournal(commonDir: item.repository)
            do {
                guard let lease = try journal.claim(id) else { return }
                try lease.update { $0.acknowledgedAt = Date() }
                lease.finish()
            } catch {
                Self.noteGitRecovery("Git recovery could not acknowledge \(id): \(error)")
                return
            }
        }
        gitRecovery.items.removeAll { $0.id == id }
    }

    /// Recreate the branch a worktree cleanup deleted, at the commit its recovery ref pinned
    /// (D12). Refuses (and keeps everything) when a branch by that name already exists; on
    /// success the branch holds the commits, so the pins are released and the record closed.
    @discardableResult
    public func restoreReclaimedBranch(_ id: String) async -> Bool {
        guard let item = gitRecovery.items.first(where: { $0.id == id }),
              item.kind == .branchRetained
        else { return false }
        let journal = GitOperationJournal(commonDir: item.repository)
        do {
            try await GitReclaimReconciler(git: GitRunner()).restoreBranch(operationID: id, in: journal)
        } catch {
            Self.noteGitRecovery("Git recovery could not restore the branch of \(id): \(error)")
            return false
        }
        gitRecovery.items.removeAll { $0.id == id }
        return true
    }

    /// The user does not want a deleted branch back: release its recovery refs and close the
    /// record (D12). The commits are then ordinary unreachable objects.
    @discardableResult
    public func releaseReclaimedBranchRecovery(_ id: String) async -> Bool {
        guard let item = gitRecovery.items.first(where: { $0.id == id }),
              item.kind == .branchRetained
        else { return false }
        let journal = GitOperationJournal(commonDir: item.repository)
        do {
            try await GitReclaimReconciler(git: GitRunner())
                .releaseRecoveryRefs(operationID: id, in: journal)
        } catch {
            Self.noteGitRecovery("Git recovery could not release the recovery refs of \(id): \(error)")
            return false
        }
        gitRecovery.items.removeAll { $0.id == id }
        return true
    }
}
