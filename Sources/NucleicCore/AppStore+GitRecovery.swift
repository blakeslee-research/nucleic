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
    /// H3 6d (delta review 7 F8, honest-use H2-8): the title of the action that removes a record that failed the app's
    /// checks (`HostGitRecoveryTexts.discardAction`), performed by ``AppStore/discardRejectedGitRecoveryRecord(_:)``.
    /// Nil on every item whose record is not one that failed the checks.
    public var discardAction: String? = nil
    /// The device and inode of the record file when it was listed: what Discard checks is still the same file.
    var discardListed: SessionFileOpen.Identity? = nil
    /// Round 6e (C-2b): the item lists a record from a newer build (the settlement `newerBuild(path:version:)`), decided
    /// on the structured case, never on a text: such a record is never offered for discarding (its owner may need it).
    var fromNewerBuild = false
    /// Round 6h (H3-D170; M52): the item is a ship's rebase that was left stopped because git set changes aside there (an
    /// autostash). The list offers End Rebase for it (`GitRecoveryRow.Action.endRebase`), performed by
    /// ``AppStore/endGitRecoveryRebase(_:)`` in ``checkoutPath``. For such an item `checkoutPath` is the folder the rebase
    /// RAN in: the record's SOURCE checkout (the chat's worktree; `reconcileIntegration` runs `rebase --abort` `in:
    /// source`), not the TARGET checkout every other item of an integration names. Decided on the app's own settlement
    /// reason (`HostGitAutostashKept(verb: "rebase").recoveryReason`, by bytes), never on a text a record holds.
    public var endsRebase: Bool = false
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
            // H3 6d (honest-use H2-8): a record that failed the checks is listed with the Discard action.
            for index in result.items.indices where result.items[index].repository == identity.commonDir {
                GitRecoveryText.offerDiscard(&result.items[index], journal: journal)
            }
        }
        return result
    }

    /// Round 6h (H3-D162; review Z, Z6g-11): the items of the records of the repository containing `repositoryRoot` that
    /// are `.retained` or `.needsAttention` and not acknowledged, listed WITHOUT reconciling: no claim, no lease, no lock
    /// file, no git beyond the one that finds the repository's common directory (the scanner's own call), and no write of
    /// any kind (`GitOperationJournal.entries()` reads by descriptor and checks every record as launch recovery does). A
    /// record in any other phase is left to launch recovery (it may be mid-operation, owned by a live process). Throws
    /// when the repository or its journal cannot be read (the caller logs and goes on).
    static func listUnfinished(repositoryRoot: String, git: GitRunner) async throws -> [GitRecoveryItem] {
        let journal = try await GitOperationJournal.forRepository(at: repositoryRoot, git: git)
        // The scanner's cheap skip: no journal folder, nothing was recorded.
        guard FileManager.default.fileExists(atPath: journal.directory) else { return [] }
        var items: [GitRecoveryItem] = []
        for entry in try journal.entries() {
            guard case .record(let record) = entry, record.acknowledgedAt == nil else { continue }
            let settlement: GitOperationReconciler.Settlement
            switch record.phase {
            case .retained: settlement = .retained(record)
            case .needsAttention: settlement = .needsAttention(record)
            default: continue
            }
            if let item = item(for: settlement, repository: journal.commonDir) { items.append(item) }
        }
        return items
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
            summary = "Branch \(GitRecoveryText.name(rc.branch)) was deleted by a worktree cleanup but held "
                + "commits no other branch has. Its tip "
                + "\(GitRecoveryText.name(rc.branchTipFinal ?? rc.branchTip ?? "?")) is kept "
                + "under \(GitRecoveryText.name(rc.tipRef ?? "a recovery ref")); restore the branch or release the ref."
        case .needsAttention:
            kind = .needsDecision
            // F8: the reason is text a record holds, so it is shown only behind the label.
            summary = "Cleaning up the worktree of branch \(GitRecoveryText.name(rc.branch)) was interrupted and "
                + "needs a decision: \(GitRecoveryText.recorded(record.attention?.reason) ?? "its outcome is unknown")."
        case .deferred(_, let why):
            kind = .needsDecision
            summary = "Recovering the interrupted cleanup of the worktree of branch "
                + "\(GitRecoveryText.name(rc.branch)) failed (\(GitRecoveryText.failure(why))); "
                + "it is retried on the next launch."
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
            summary = "Promoting work onto \(GitRecoveryText.name(p.baseRef)) was interrupted and needs a decision: "
                + "\(GitRecoveryText.recorded(record.attention?.reason) ?? "its outcome is unknown"). "
                + "Further promotions onto it wait until this is acknowledged."
        case .deferred(_, let why):
            summary = "Recovering the interrupted promotion onto \(GitRecoveryText.name(p.baseRef)) failed "
                + "(\(GitRecoveryText.failure(why))); it is retried on the next launch."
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
            // F8: the reason is text a record holds, so it is shown only behind the label.
            let why = GitRecoveryText.recorded(record.stash?.retainedReason)
                ?? "it could not be restored automatically"
            return make(record, .stashRetained,
                "Uncommitted changes set aside before merging \(GitRecoveryText.name(record.source.branch)) into "
                    + "\(GitRecoveryText.name(record.target.ref)) are kept in stash "
                    + "\(GitRecoveryText.name(record.stash?.oid ?? "?")): \(why).")
        case .needsAttention(let record):
            return make(record, .needsDecision,
                "Merging \(GitRecoveryText.name(record.source.branch)) into "
                    + "\(GitRecoveryText.name(record.target.ref)) was interrupted and needs a decision: "
                    + "\(GitRecoveryText.recorded(record.attention?.reason) ?? "its outcome is unknown").")
        case .deferred(let record, let why):
            guard var item = make(record, .needsDecision,
                "Recovering the interrupted merge of \(GitRecoveryText.name(record.source.branch)) into "
                    + "\(GitRecoveryText.name(record.target.ref)) failed (\(GitRecoveryText.failure(why))); "
                    + "it is retried on the next ship.")
            else { return nil }
            // Round 6h (H3-D170; M52): a rebase left stopped because of an autostash is ended by the app (End Rebase), in
            // the folder it ran in: the SOURCE checkout, not the target checkout `make` names. The reason is the app's
            // own fixed text (the one producer is `HostGitAutostashKept`, `GitOperationReconciler.settle`), compared by
            // bytes; a record's own words can never equal it by accident, and nothing a record holds decides this.
            if HostPathBytes.same(why, HostGitAutostashKept(verb: "rebase").recoveryReason),
               !record.source.checkout.worktreePath.isEmpty {
                item.endsRebase = true
                item.checkoutPath = record.source.checkout.worktreePath
            }
            return item
        case .unreadable(let path, let reason):
            // Round 6g (review RD, RD6f-7; H3-D136 revised; M49a): the journal FOLDER itself (by bytes) cannot be
            // acted on by any store action (Discard names one entry file), so its text gives the user's way out
            // instead of claiming that operations wait for an action the list does not have. An unreadable ENTRY
            // keeps today's text: it does hold operations up, and `offerDiscard` gives it Discard.
            let escapedReason = GitRecoveryText.escaped(reason, limit: 160)
            let summary = HostPathBytes.same(path, GitOperationJournal(commonDir: repository).directory)
                ? HostGitRecoveryTexts.journalFolderUnreadable(reason: escapedReason)
                : "A Git operation journal could not be read (\(escapedReason)); "
                    + "operations on this repository wait until it is resolved."
            return GitRecoveryItem(
                id: path, kind: .journalUnreadable, repository: repository, checkoutPath: nil,
                targetRef: nil, sourceBranch: nil, summary: summary, stashOID: nil, recoveryRef: nil)
        case .newerBuild(let path, let version):
            // Round 6e (C-2b): the structured newer-build case. Its text is the app's own (the version is a number, so
            // nothing the record says as text is shown); the item is marked so `offerDiscard` keeps its own summary.
            // Round 6f (RC-11, H3-D136): it is offered Discard, behind M40's warning in the list
            // (`GitRecoveryPresentation.newerBuildDiscardWarning`, which names the changes that may sit in a stash).
            var item = GitRecoveryItem(
                id: path, kind: .journalUnreadable, repository: repository, checkoutPath: nil,
                targetRef: nil, sourceBranch: nil,
                summary: "A Git operation record in this repository was written by a version of Nucleic "
                    + GitRecoveryText.newerBuildMarker + " (record format \(version)); operations on this repository "
                    + "wait until that version of Nucleic finishes it, or until Nucleic is updated.",
                stashOID: nil, recoveryRef: nil)
            item.fromNewerBuild = true
            return item
        }
    }
}

extension AppStore {
    #if canImport(os)
    nonisolated private static let gitRecoveryLog = Logger(subsystem: "com.nucleic", category: "git-recovery")
    #endif

    #if DEBUG
    /// Round 6h (tests only; task-local, as every host-git seam is): what launch recovery and the list's refresh let a test
    /// see. Release: compiled out.
    enum GitRecoveryTestHooks {
        /// Called inside the staging sweep's detached task with whether `gitRecovery.items` was already non-empty when the
        /// sweep was started (X6g-3: the sweep runs after the list is published). The caller reads it before it detaches
        /// (a detached task does not inherit task-local values).
        @TaskLocal static var testSweepSawRecoveryItems: (@Sendable (Bool) -> Void)?
        /// Every line `noteGitRecovery` is given, instead of the logger (the launch log's wording is part of the contract).
        @TaskLocal static var testLogCapture: (@Sendable (String) -> Void)?
    }
    #endif

    nonisolated static func noteGitRecovery(_ line: String) {
        #if DEBUG
        if let capture = GitRecoveryTestHooks.testLogCapture {
            capture(line)
            return
        }
        #endif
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
        // Host-git plan 3.2, 3.12.2 and 3.12.4 (part J): every project of the database, archived ones included, joins
        // this store's trust snapshot before any repository below is touched. Then the one launch call: each pending
        // config replay completed, the `.git` pointer of every recorded chat worktree fixed up, and the app's own
        // profile folders of repositories no longer recorded swept (never the SDK's, H3-D117).
        HostGitTrust.merge(projects: projects, by: self)
        // Round 6g (review RA, RA6f-4): the staging folders of set-ups that crashed are swept, with every root of the
        // database in the snapshot (the sweep refuses a staging folder inside an agent-writable root); the call is the
        // LAST statement of this function (round 6h, review X, X6g-3), after the list is published, because it can wait
        // on the removal of a large leftover and nothing else in launch recovery may wait behind that. The snapshot is
        // taken here, right after the merge above, so it is the one that holds every root.
        // Integration 6b: ONE data root for the whole of launch recovery, resolved here before anything is detached (a
        // detached task does not inherit task-local values, so it must never resolve the root itself).
        let sweepTrust = HostGitTrust.current
        let launchDataRoot = NucleicPaths.dataRoot
        // H3 round 6e (review B9): the index write-back's launch settlement runs only now, with every project of the
        // database in the snapshot it reads (`HostGitTrust.current`): its one safety check refuses records whose data
        // root, journal or copy folder lies inside an agent-writable root, so that check must see every root first. It
        // runs no git: it writes indexes back from the app's own copies and removes the app's stale locks, off the main
        // actor. When the projects cannot be loaded (the return above) it does not run this launch.
        await HostGitIndexWriteBack.recoverAtLaunch(dataRoot: launchDataRoot)
        let sessions = (try? await database.loadAllSessions()) ?? []
        let rootsByProject = Dictionary(
            projects.map { ($0.id, $0.rootPath) }, uniquingKeysWith: { first, _ in first })
        let worktrees = sessions.compactMap { session -> (projectRoot: String, worktreePath: String)? in
            guard let path = session.worktreePath, !path.isEmpty,
                  let root = rootsByProject[session.projectID]
            else { return nil }
            return (projectRoot: root, worktreePath: path)
        }
        // The runner's inert probe, never a full runner: every probe call runs under the repository's lock (integration
        // round 5a, S-B; supervisor batch 6).
        let recoveryTrust = HostGitTrust.current
        await HostGitLaunchRecovery.run(
            worktrees: worktrees, trust: recoveryTrust, dataRoot: NucleicPaths.dataRoot,
            probe: await GitRunner().inertProbe(trust: recoveryTrust))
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
            // F8: the public log gets the kind and the (escaped, bounded) id, never the text a record holds: the id of
            // an unreadable entry is a file name an agent chose.
            // Round 6h (X6g-3's neighbour, the 6g note): a record from a newer build is offered Discard too, so the log
            // names which of the two it is (the structured flag, never a text).
            Self.noteGitRecovery(
                "Git recovery needs the user: \(GitRecoveryText.escaped(item.id, limit: 200)) [\(item.kind.rawValue)]"
                    + (item.discardAction == nil
                        ? "" : (item.fromNewerBuild ? " (a record of a newer build)" : " (a record that failed the checks)")))
        }
        // Round 6h (review X, X6g-3): the staging sweep, last. Off the main actor at utility priority, as the scan above
        // is, so a slow disk never holds the main actor; it swallows every error. Awaited, so the function returns when
        // the sweep has. DEBUG: a test sees whether the list was already published when the sweep started (read here,
        // on the main actor, because the detached task does not inherit task-locals).
        #if DEBUG
        let sweepHook = GitRecoveryTestHooks.testSweepSawRecoveryItems
        let listWasPublished = !gitRecovery.items.isEmpty
        #endif
        await Task.detached(priority: .utility) {
            #if DEBUG
            sweepHook?(listWasPublished)
            #endif
            GitRunner.sweepStagingAtLaunch(trust: sweepTrust, dataRoot: launchDataRoot)
        }.value
    }

    /// H3 6d (honest-use H2-8): the user chose Discard on a record that failed the app's checks. Removes exactly that
    /// record file, through a descriptor of the journal folder and without following a link, after checking it is still
    /// the same file (device and inode) that was listed; runs no git and touches nothing else (a record that the user
    /// then no longer sees in the list was removed here, or was already gone). Returns false, leaving the item listed,
    /// when it is not a discardable item, the entry was replaced since it was listed (the list is stale: the next
    /// launch lists the new entry), or the removal failed.
    @discardableResult
    public func discardRejectedGitRecoveryRecord(_ id: String) async -> Bool {
        guard let item = gitRecovery.items.first(where: { $0.id == id }),
              item.kind == .journalUnreadable, item.discardAction != nil, let listed = item.discardListed
        else { return false }
        let journal = GitOperationJournal(commonDir: item.repository)
        do {
            try journal.discardRejectedRecord(atPath: item.id, listed: listed)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            // Already gone: nothing is left to hold anything up.
        } catch {
            Self.noteGitRecovery("Git recovery could not discard a rejected record: \(GitRecoveryText.escaped("\(error)", limit: 200))")
            return false
        }
        Self.noteGitRecovery("Git recovery discarded a record that failed the checks")
        gitRecovery.items.removeAll { $0.id == id }
        return true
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

    /// Round 6h (H3-D162; review Z, Z6g-11): lists, WITHOUT reconciling, the journal records of the repository at
    /// `repositoryRoot` that are `.retained` or `.needsAttention` and not acknowledged, and merges their items into
    /// `gitRecovery.items` by id; called by the store after every integration.
    ///
    /// A ship that retains its set-aside changes (or needs the user) used to show them only at the next launch; now the
    /// list shows them as soon as the ship is over. Nothing is claimed, settled or written (the listing is
    /// ``GitRecoveryScanner/listUnfinished(repositoryRoot:git:)``, off the main actor); an item already listed under the
    /// same id is replaced by the freshly built one, a new id is appended, and nothing is ever removed here (the items of
    /// other records, the unreadable ones among them, stay as they are). Never throws: a repository or journal that
    /// cannot be read is one log line without a path (launch recovery lists it at the next start, as before).
    func refreshGitRecoveryItems(repositoryRoot: String) async {
        let listed: [GitRecoveryItem]
        do {
            listed = try await GitRecoveryScanner.listUnfinished(repositoryRoot: repositoryRoot, git: GitRunner())
        } catch {
            // No path in the line: the unreadable-repository error names the folder it was asked about.
            let reason: String
            if let journalError = error as? GitOperationJournalError, case .repositoryUnreadable = journalError {
                reason = "the repository could not be read"
            } else {
                reason = GitRecoveryText.escaped("\(error)", limit: 200)
            }
            Self.noteGitRecovery("Git recovery could not list a repository's records after a ship: \(reason)")
            return
        }
        for item in listed {
            if let index = gitRecovery.items.firstIndex(where: { $0.id == item.id }) {
                gitRecovery.items[index] = item
            } else {
                gitRecovery.items.append(item)
            }
        }
    }

    /// Round 6h (H3-D170; M52): the user chose End Rebase on a ship's rebase that was left stopped because git set changes
    /// aside there (an autostash; the item's `endsRebase`). Ends the rebase through the hardened runner without bringing
    /// those changes back: `HostGitPlumbingCommit.endRebaseKeepingChanges` runs `rebase --quit` (git stores the autostash
    /// in the repository's stash list) and points HEAD back at the chat's branch, touching no file and moving no branch.
    /// It runs in the item's `checkoutPath` (the folder the rebase ran in: the record's source checkout) with the
    /// record's source branch (`sourceBranch`), after checking that folder still belongs to the repository the item was
    /// listed for. On success the item is acknowledged (the record stays as evidence; the item leaves the list) and the
    /// result is whether it did. On failure the item stays and `lastError` says why: git's own words, escaped and
    /// bounded, behind "Nucleic couldn't end the rebase" (``GitRecoveryText/endRebaseFailureText(_:)``). Returns false,
    /// with `lastError` set, for an item that is not a stopped rebase or whose folder changed since it was listed.
    @discardableResult
    public func endGitRecoveryRebase(_ id: String) async -> Bool {
        guard let item = gitRecovery.items.first(where: { $0.id == id }),
              item.kind == .needsDecision, item.endsRebase,
              let checkout = item.checkoutPath, !checkout.isEmpty
        else {
            lastError = GitRecoveryPresentation.actionFailedText
            return false
        }
        let git = GitRunner()
        // The record is the agent's to write, so the folder it names is checked again now: it must still be a checkout of
        // THIS repository (never another repository of the user's that a swapped path leads to).
        guard let identity = await GitOperationSafety.identity(of: checkout, git: git),
              HostPathBytes.same(identity.commonDir, item.repository)
        else {
            Self.noteGitRecovery("Git recovery did not end a rebase: its folder is no longer a checkout of the repository")
            lastError = GitRecoveryPresentation.actionFailedText
            return false
        }
        do {
            try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: git, in: checkout, branch: item.sourceBranch)
        } catch {
            Self.noteGitRecovery("Git recovery could not end a rebase: \(GitRecoveryText.escaped("\(error)", limit: 200))")
            lastError = GitRecoveryText.endRebaseFailureText(error)
            return false
        }
        Self.noteGitRecovery("Git recovery ended a stopped rebase; its changes stay in the repository's stash list")
        await acknowledgeGitRecoveryItem(id)
        if gitRecovery.items.contains(where: { $0.id == id }) {
            // The rebase is ended, but the record could not be acknowledged (a live process holds it, or it could not be
            // updated): the item stays, with Acknowledge still offered.
            lastError = GitRecoveryPresentation.actionFailedText
            return false
        }
        return true
    }
}

/// What the recovery list and its log may say about text a journal record holds (H3 6d, delta review 7 F8).
///
/// The journal lies inside the repository's git directory, so every byte of a record can be written by the agent. A
/// reason, a branch name or a stash note in it is therefore never shown as the app's own words: free text is shown only
/// behind `HostGitRecoveryTexts.recordedLabel`, escaped and bounded here first, and nothing a record holds goes into a
/// public log line. The app's own sentences (the ones around the text) are fixed in this file.
enum GitRecoveryText {
    /// The reason text a failed recovery carries when the app itself made it: shown as the app's, because no record's
    /// text can equal it by accident and the reconcilers produce exactly these (`HostGitAutostashKept.description`,
    /// `reconcileAll`'s "lease already released").
    ///
    /// Round 6e: the autostash texts are held in exactly the form their one producer gives a settlement,
    /// `HostGitAutostashKept.recoveryReason` (GitOperationJournal's `settle`), which is the form WITHOUT a folder (the
    /// record already names the checkout); the folder form (`description`) goes only into errors and logs, never into a
    /// settlement. Both verbs: the merge text (M16b) and the rebase text (M16b-rebase).
    static let appFailureTexts: Set<String> = [
        HostGitAutostashKept(verb: "merge").recoveryReason,
        HostGitAutostashKept(verb: "rebase").recoveryReason,
        "lease already released",
    ]

    /// The phrase the app's own text for a record from a newer build carries (`GitRecoveryScanner.item`, the
    /// `newerBuild` arm). Round 6e (C-2b): nothing DECIDES on it any more (`offerDiscard` uses the structured case).
    static let newerBuildMarker = "newer than this build"

    /// `text` with every character a terminal or a reader could be misled by made visible, at most `limit` code points of
    /// output (then `…`): line breaks and tabs and other spaces become one space (runs collapsed), controls, format and
    /// other non-printing code points (escape, bidirectional overrides, zero-width marks, U+2028/2029, private use,
    /// unassigned) become `\u{XXXX}`, a backslash and the curly quotation marks that frame the label become escapes too.
    static func escaped(_ text: String, limit: Int) -> String {
        var output = String.UnicodeScalarView()
        var count = 0
        var previousSpace = false
        func put(_ piece: String) -> Bool {
            let scalars = piece.unicodeScalars
            guard count + scalars.count <= limit else { return false }
            output.append(contentsOf: scalars)
            count += scalars.count
            return true
        }
        for scalar in text.unicodeScalars {
            let piece: String
            let isSpace: Bool
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator:
                piece = " "
                isSpace = true
            case .control where scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar.value == 0x85:
                piece = " "
                isSpace = true
            case .control, .format, .surrogate, .privateUse, .unassigned:
                piece = "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                isSpace = false
            default:
                if scalar == "\\" || scalar.value == 0x201C || scalar.value == 0x201D {
                    piece = "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                } else {
                    piece = String(scalar)
                }
                isSpace = false
            }
            if isSpace && previousSpace { continue }
            guard put(piece) else {
                var cut = String(output)
                cut += "…"
                return cut
            }
            previousSpace = isSpace
        }
        return String(output)
    }

    /// A branch, ref or object name from a record, as a name inside the app's sentence: escaped and bounded, so an
    /// honest name reads as it is and a hostile one cannot carry a line break or an escape sequence.
    static func name(_ text: String) -> String {
        escaped(text, limit: 120)
    }

    /// Free text from a record behind the label (`HostGitRecoveryTexts.recorded(_:)`: "recorded in the repository:
    /// “…”"), escaped and bounded first; nil when there is nothing to show.
    static func recorded(_ text: String?) -> String? {
        guard let text else { return nil }
        return HostGitRecoveryTexts.recorded(escaped(text, limit: 200))
    }

    /// The reason a settlement was deferred: the app's own text as it is, anything else (an error's description may
    /// quote the repository: file names, ref names, git's own words) behind the label.
    static func failure(_ why: String) -> String {
        if appFailureTexts.contains(why) { return why }
        return recorded(why) ?? "no reason was given"
    }

    /// Round 6h (H3-D170): the `lastError` of an End Rebase that failed: "Nucleic couldn't end the rebase: " and the
    /// reason, escaped and bounded like every free text here. For git's own failure (`GitError.commandFailed`) the reason
    /// is git's stderr only, never the command (the argv names a git command, and no text for a repository an agent can
    /// write may); for a refusal of the hardened runner it is the refusal's own text (W0's, no command); for anything
    /// else the error's description.
    static func endRebaseFailureText(_ error: Error) -> String {
        let reason: String
        if let failure = error as? GitError, case .commandFailed(_, _, let stderr) = failure {
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            reason = trimmed.isEmpty ? "no reason was given" : trimmed
        } else {
            reason = "\(error)"
        }
        return "Nucleic couldn't end the rebase: \(escaped(reason, limit: 200))"
    }

    /// Makes `item` the Discard item of a record that failed the checks, when it is one: an unreadable entry whose id is
    /// a file `<name>.json` in `journal`'s folder (so not the folder itself, not an operation's record), and that can be
    /// identified now. Its summary becomes the fixed text of `HostGitRecoveryTexts.rejectedRecord(subject:)` (what the
    /// record says is never shown), its action `Discard`.
    ///
    /// Round 6g (RD6f-7, M49b): an unreadable entry that can no longer be identified (it changed after it was listed)
    /// gets no action and the summary `HostGitRecoveryTexts.journalEntryChanged` (restart to list it again); the journal
    /// folder's own item keeps its text (M49a) and gets no action either. Round 6h (M49c): for a record from a newer
    /// build the summary is `HostGitRecoveryTexts.journalEntryChangedNewerBuild`, which says it was a newer version's.
    ///
    /// Round 6f (RC-11, H3-D136): a record from a newer build (the structured case, `fromNewerBuild`, never a text, round
    /// 6e C-2b) is offered too, so it has a way out: it keeps its own summary (the app's text that names it as a newer
    /// build's, not the rejected-record text), and the list shows Discard for it only behind a warning
    /// (`GitRecoveryRow.discardWarning`).
    static func offerDiscard(_ item: inout GitRecoveryItem, journal: GitOperationJournal) {
        guard item.kind == .journalUnreadable else { return }
        guard let listed = journal.listedIdentity(ofEntryAt: item.id) else {
            // Round 6g (review RD, RD6f-7; M49b): an item that is not the journal folder and names no entry that can be
            // identified now changed after it was listed: no action is offered, and the summary says to restart. The
            // journal folder keeps its own text (M49a), which already gives the way out.
            // Round 6h (the 6g note; M49c): a record from a newer build says so (its own text, which names the newer
            // version), decided on the structured flag, never on a text; every other unreadable entry keeps M49b.
            if !HostPathBytes.same(item.id, journal.directory) {
                item.summary = item.fromNewerBuild
                    ? HostGitRecoveryTexts.journalEntryChangedNewerBuild : HostGitRecoveryTexts.journalEntryChanged
            }
            return
        }
        if !item.fromNewerBuild {
            item.summary = HostGitRecoveryTexts.rejectedRecord(subject: HostGitRefusal.thisRepository)
        }
        item.discardAction = HostGitRecoveryTexts.discardAction
        item.discardListed = listed
    }
}
