import Foundation
import Testing

@testable import NucleicCore

/// Incident D12 (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`): a worktree reclaim or discard is
/// journaled, pins the branch tip (and the WIP commit it makes) under `refs/nucleic-recovery/`
/// before it removes the checkout or deletes the branch, refuses a checkout that is mid-operation
/// or unreadable, and is settled at launch from what the repository proves. Each "kill" is a
/// ``GitOperationSimulatedCrash`` at a checkpoint: the lease releases its lock and writes nothing,
/// exactly as a SIGKILL there would leave the repository and journal.
@Suite("Git reclaim recovery — journaled worktree removal, pinned tips")
struct GitReclaimRecoveryTests {
    struct Fixture {
        let repo: GitTestRepo
        let manager: GitWorktreeManager
        let project: Project
        let worktree: Worktree
        let commonDir: String
        /// `refs/heads/<branch>` with the session's committed work, before any reclaim.
        let tipBefore: String
        var journal: GitOperationJournal { GitOperationJournal(commonDir: commonDir) }
        var branchRef: String { "refs/heads/\(worktree.branch)" }
    }

    /// A session branch with one commit nothing else holds (`feature.txt`) and an uncommitted
    /// file (`wip.txt`) in its worktree that a reclaim must commit as WIP.
    private func fixture(uncommitted: Bool = true) async throws -> Fixture {
        let repo = try await GitTestRepo()
        let manager = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "d12")
        try repo.write("feature.txt", "feature\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "session work"))
        if uncommitted { try repo.write("wip.txt", "uncommitted\n", in: wt.path) }
        let identity = try #require(await GitOperationSafety.identity(of: repo.root, git: repo.git))
        let tip = try await repo.revParse("refs/heads/\(wt.branch)")
        return Fixture(
            repo: repo, manager: manager, project: project, worktree: wt,
            commonDir: identity.commonDir, tipBefore: tip)
    }

    private func crash(
        _ f: Fixture, at checkpoint: GitOperationCheckpoint, deleting: Bool = true,
        discard: Bool = false
    ) async throws {
        GitOperationCrashInjection.arm(checkpoint, commonDir: f.commonDir)
        defer { GitOperationCrashInjection.disarm(commonDir: f.commonDir) }
        await #expect(throws: GitOperationSimulatedCrash(checkpoint: checkpoint)) {
            if discard {
                try await f.manager.discard(f.worktree, in: f.project, force: true)
            } else {
                try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: deleting)
            }
        }
    }

    private func recover(_ f: Fixture) async -> GitRecoveryScanner.Result {
        await GitRecoveryScanner.scan(repositories: [f.repo.root], git: f.repo.git)
    }

    private func records(_ f: Fixture) throws -> [GitOperationRecord] {
        try f.journal.entries().compactMap {
            if case .record(let r) = $0 { return r }
            return nil
        }
    }

    private func recoveryRefs(_ f: Fixture) async throws -> [String: String] {
        let out = try await f.repo.git.checked(
            ["for-each-ref", "--format=%(refname) %(objectname)", "refs/nucleic-recovery/"],
            in: f.repo.root)
        var refs: [String: String] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { refs[String(parts[0])] = String(parts[1]) }
        }
        return refs
    }

    private func branchTip(_ f: Fixture) async throws -> String? {
        let r = try await f.repo.run(["rev-parse", "--verify", "--quiet", f.branchRef])
        return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private func dirExists(_ f: Fixture) -> Bool {
        FileManager.default.fileExists(atPath: f.worktree.path)
    }

    private func show(_ f: Fixture, _ rev: String, _ path: String) async throws -> String? {
        let r = try await f.repo.run(["show", "\(rev):\(path)"])
        return r.ok ? r.stdout : nil
    }

    /// Nothing of the operation is left: no record, no pin.
    private func expectSettled(_ f: Fixture) async throws {
        #expect(try records(f).isEmpty)
        #expect(try await recoveryRefs(f).isEmpty)
    }

    // MARK: the uninterrupted paths

    @Test func reclaimKeepingTheBranchLeavesNoJournalAndNoPins() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project)
        #expect(!dirExists(f))
        let tip = try #require(try await branchTip(f))
        #expect(tip != f.tipBefore)  // the WIP commit
        #expect(try await show(f, tip, "wip.txt") == "uncommitted\n")
        try await expectSettled(f)
    }

    @Test func reclaimDeletingAnAlreadyMergedBranchReleasesItsPins() async throws {
        let f = try await fixture(uncommitted: false)
        defer { f.repo.cleanup() }
        try await f.repo.plain(["merge", "--no-ff", "-m", "land", f.worktree.branch])
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        #expect(try await branchTip(f) == nil)
        try await expectSettled(f)
    }

    @Test func reclaimDeletingAnUnmergedBranchKeepsItsTipPinnedUntilTheUserDecides() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        #expect(!dirExists(f))
        #expect(try await branchTip(f) == nil)

        let record = try #require(try records(f).first)
        #expect(record.kind == GitOperationRecord.reclaimKind)
        #expect(record.phase == .retained)
        let rc = try #require(record.reclaim)
        #expect(rc.wipCommitted)
        #expect(rc.step == .branchDeleted)
        let refs = try await recoveryRefs(f)
        #expect(refs[GitOperationJournal.recoveryRef(record.operationID, "tip")] == f.tipBefore)
        let head = try #require(rc.headOID)
        #expect(refs[GitOperationJournal.recoveryRef(record.operationID, "head")] == head)
        #expect(try await show(f, head, "wip.txt") == "uncommitted\n")

        // Launch recovery offers the pinned tip back, and offers it again until it is resolved.
        for _ in 0..<2 {
            let result = await recover(f)
            let item = try #require(result.items.first)
            #expect(result.items.count == 1)
            #expect(item.kind == .branchRetained)
            #expect(item.id == record.operationID)
            #expect(item.sourceBranch == f.worktree.branch)
            #expect(item.tipOID == head)
            #expect(item.recoveryRef == GitOperationJournal.recoveryRef(record.operationID, "tip"))
        }
        #expect(try await recoveryRefs(f).count == 2)
    }

    @Test func restoringARetainedBranchRecreatesItAtTheWIPCommitAndReleasesThePins() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        let record = try #require(try records(f).first)
        let wip = try #require(record.reclaim?.headOID)

        let restored = try await GitReclaimReconciler(git: f.repo.git)
            .restoreBranch(operationID: record.operationID, in: f.journal)
        #expect(restored == wip)
        #expect(try await branchTip(f) == wip)
        try await expectSettled(f)
    }

    @Test func restoreRefusesToOverwriteABranchThatExists() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        let record = try #require(try records(f).first)
        try await f.repo.run(["branch", f.worktree.branch, "main"])
        await #expect(throws: GitReclaimError.branchExists(f.worktree.branch)) {
            try await GitReclaimReconciler(git: f.repo.git)
                .restoreBranch(operationID: record.operationID, in: f.journal)
        }
        #expect(try await branchTip(f) == (try await f.repo.revParse("main")))
        #expect(try await recoveryRefs(f).count == 2)  // nothing was released
        #expect(try records(f).count == 1)
    }

    @Test func releasingRetainedRefsClosesTheRecordWithoutTouchingTheRepository() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        let record = try #require(try records(f).first)
        try await GitReclaimReconciler(git: f.repo.git)
            .releaseRecoveryRefs(operationID: record.operationID, in: f.journal)
        try await expectSettled(f)
        #expect(try await branchTip(f) == nil)
    }

    @Test func aRetainedTipIsReleasedOnlyOnceItIsProvenReachableElsewhere() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        let record = try #require(try records(f).first)
        let headRef = GitOperationJournal.recoveryRef(record.operationID, "head")

        // Unmerged: a launch scan keeps the pins.
        _ = await recover(f)
        #expect(try await recoveryRefs(f).count == 2)

        // Land the work on main (merging the pinned commit, not the branch): now it is held
        // elsewhere, and the next launch releases the pins by proof alone.
        try await f.repo.plain(["merge", "--no-ff", "-m", "land", headRef])
        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        try await expectSettled(f)
    }

    @Test func discardLeavesNoJournalAndNoPins() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.manager.discard(f.worktree, in: f.project, force: true)
        #expect(!dirExists(f))
        #expect(try await branchTip(f) == nil)
        try await expectSettled(f)
    }

    // MARK: kills at each boundary of a branch-deleting reclaim

    @Test func killAfterIntentChangesNothing() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimIntent)
        let record = try #require(try records(f).first)
        #expect(record.phase == .intent)
        #expect(record.reclaim?.step == .intent)
        #expect(record.reclaim?.branchTip == f.tipBefore)
        #expect(try await recoveryRefs(f).isEmpty)  // the pin names are reserved, not created

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        #expect(dirExists(f))
        #expect(try await branchTip(f) == f.tipBefore)
        try await expectSettled(f)
    }

    @Test func killAfterThePinIsCreatedButNotJournaled() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimPinned)
        let record = try #require(try records(f).first)
        #expect(record.reclaim?.step == .intent)
        // The ref exists although its receipt does not: it was named in the intent.
        #expect(try await recoveryRefs(f)[GitOperationJournal.recoveryRef(record.operationID, "tip")]
            == f.tipBefore)

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(dirExists(f))
        #expect(try await branchTip(f) == f.tipBefore)
        try await expectSettled(f)
    }

    @Test func killAfterTheWIPCommitKeepsTheWIPOnTheBranch() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimWIP)
        let record = try #require(try records(f).first)
        #expect(record.reclaim?.step == .wipIntent)
        let tip = try #require(try await branchTip(f))
        #expect(tip != f.tipBefore)
        #expect(dirExists(f))

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(dirExists(f))
        #expect(try await branchTip(f) == tip)
        #expect(try await show(f, tip, "wip.txt") == "uncommitted\n")
        try await expectSettled(f)
    }

    @Test func killBeforeTheRemovalLeavesAnIntactCheckoutAndRecoveryClosesIt() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimRemoveIntent)
        let record = try #require(try records(f).first)
        #expect(record.reclaim?.step == .removeIntent)
        #expect(record.phase == .integrating)
        #expect(dirExists(f))
        #expect(try await recoveryRefs(f).count == 2)

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        #expect(dirExists(f))
        #expect(try await branchTip(f) != nil)
        try await expectSettled(f)
    }

    @Test func killAfterTheRemovalBeforeItsReceiptKeepsTheBranchAndRestoreWorks() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimRemoved)
        #expect(!dirExists(f))
        #expect(try await records(f).first?.reclaim?.step == .removeIntent)
        #expect(try await recoveryRefs(f).count == 2)

        let result = await recover(f)
        #expect(result.items.isEmpty)
        try await expectSettled(f)
        // The branch (with its WIP commit) is all `restore` needs.
        #expect(try await f.manager.restore(f.worktree, in: f.project) == .restored)
        #expect(f.repo.read("wip.txt", in: f.worktree.path) == "uncommitted\n")
    }

    @Test func killBeforeTheBranchDeleteLeavesTheBranchForTheNextSweep() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimBranchIntent)
        #expect(!dirExists(f))
        #expect(try await branchTip(f) != nil)
        #expect(try await records(f).first?.reclaim?.step == .branchDeleteIntent)

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(try await branchTip(f) != nil)  // recovery never deletes a branch itself
        try await expectSettled(f)

        // The sweep's catch-up: checkout gone, branch still owed — finishes it, pinned. The tip
        // it pins is the WIP commit the interrupted pass made.
        let wipTip = try #require(try await branchTip(f))
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        #expect(try await branchTip(f) == nil)
        let record = try #require(try records(f).first)
        #expect(record.phase == .retained)
        #expect(try await recoveryRefs(f)
            == [GitOperationJournal.recoveryRef(record.operationID, "tip"): wipTip])
    }

    @Test func killAfterTheBranchDeleteKeepsTheTipPinnedAndOffersItBack() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimBranchDeleted)
        let before = try #require(try records(f).first)
        #expect(before.reclaim?.step == .branchDeleteIntent)  // the delete ran; its receipt did not
        #expect(try await branchTip(f) == nil)
        // The window the pins exist for: the branch is gone and only they hold the commits.
        let pinned = try await recoveryRefs(f)
        #expect(pinned[GitOperationJournal.recoveryRef(before.operationID, "tip")] == f.tipBefore)
        let wip = try #require(before.reclaim?.headOID)
        #expect(pinned[GitOperationJournal.recoveryRef(before.operationID, "head")] == wip)

        let result = await recover(f)
        let item = try #require(result.items.first)
        #expect(item.kind == .branchRetained)
        #expect(item.tipOID == wip)
        #expect(try await recoveryRefs(f) == pinned)

        let restored = try await GitReclaimReconciler(git: f.repo.git)
            .restoreBranch(operationID: before.operationID, in: f.journal)
        #expect(restored == wip)
        #expect(try await show(f, f.worktree.branch, "wip.txt") == "uncommitted\n")
        try await expectSettled(f)
    }

    @Test func aSecondLaunchChangesNothingAboutARetainedTip() async throws {
        // Concluding has no checkpoint to cross on the retain path; the kill lands on the last
        // one before it (the branch delete's receipt) and recovery runs the same conclusion.
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimBranchDeleted)
        _ = await recover(f)
        let second = await recover(f)  // a second launch changes nothing
        #expect(second.items.count == 1)
        #expect(try await records(f).count == 1)
        #expect(try await recoveryRefs(f).count == 2)
    }

    @Test func killWhileConcludingAKeptBranchReclaimFinishesFromWherePinsWereReleased() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimConcluded, deleting: false)
        let record = try #require(try records(f).first)
        #expect(record.phase != .completed)
        #expect(!dirExists(f))
        #expect(try await recoveryRefs(f).isEmpty)  // the pins were released before the kill

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        #expect(try await branchTip(f) != nil)
        try await expectSettled(f)
    }

    // MARK: a kill during a discard

    @Test func killDuringADiscardLeavesThePinUntilRecoveryReleasesIt() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimBranchDeleted, discard: true)
        let record = try #require(try records(f).first)
        #expect(record.reclaim?.flavor == .discard)
        #expect(try await branchTip(f) == nil)
        #expect(try await recoveryRefs(f)[GitOperationJournal.recoveryRef(record.operationID, "tip")]
            == f.tipBefore)

        // The caller asked for this work to go, so recovery completes the discard.
        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        try await expectSettled(f)
    }

    @Test func killDuringADiscardBeforeTheBranchDeleteKeepsTheBranch() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimRemoved, discard: true)
        #expect(!dirExists(f))
        #expect(try await branchTip(f) == f.tipBefore)
        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(try await branchTip(f) == f.tipBefore)
        try await expectSettled(f)
    }

    // MARK: refusals

    @Test func aMidMergeWorktreeIsNotCommittedOrRemoved() async throws {
        let f = try await fixture(uncommitted: false)
        defer { f.repo.cleanup() }
        try f.repo.write("conflict.txt", "branch\n", in: f.worktree.path)
        try await f.manager.finalize(f.worktree, commit: .auto(message: "branch side"))
        try f.repo.write("conflict.txt", "main\n")
        try await f.repo.run(["add", "-A"])
        try await f.repo.run(["commit", "-m", "main side"])
        let mergeStatus = try await f.repo.plain(["merge", "main"], in: f.worktree.path)
        #expect(mergeStatus == 1)  // git's conflict exit status (plain git: the agent's own merge)
        let headBefore = try await f.repo.revParse("HEAD", in: f.worktree.path)

        await #expect(throws: GitOperationSafety.UnsafeCheckout.self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        #expect(dirExists(f))
        #expect(try await f.repo.revParse("HEAD", in: f.worktree.path) == headBefore)
        #expect(try await branchTip(f) != nil)
        #expect(try await f.repo.run(["ls-files", "--unmerged"], in: f.worktree.path).stdout.isEmpty == false)
        try await expectSettled(f)
    }

    @Test func anUnresolvedRecordOnTheCheckoutBlocksReclaimAndDiscardUntilAcknowledged() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimRemoveIntent)
        // The removal "began": something deleted a tracked file out of the checkout.
        try FileManager.default.removeItem(
            atPath: (f.worktree.path as NSString).appendingPathComponent("README.md"))
        let result = await recover(f)
        let item = try #require(result.items.first)
        #expect(item.kind == .needsDecision)
        #expect(dirExists(f))
        let record = try #require(try records(f).first)
        #expect(record.phase == .needsAttention)
        let refsBefore = try await recoveryRefs(f)
        #expect(refsBefore.count == 2)

        await #expect(throws: GitOperationJournalError.self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        await #expect(throws: GitOperationJournalError.self) {
            try await f.manager.discard(f.worktree, in: f.project, force: true)
        }
        #expect(dirExists(f))
        #expect(try await branchTip(f) != nil)
        #expect(try await recoveryRefs(f) == refsBefore)

        // Acknowledged: the user has seen it. The evidence (record, pins) stays; the block goes.
        let lease = try #require(try f.journal.claim(record.operationID))
        try lease.update { $0.acknowledgedAt = Date() }
        lease.finish()
        try await f.manager.reclaim(f.worktree, in: f.project)
        #expect(!dirExists(f))
        #expect(try await recoveryRefs(f).count >= refsBefore.count)
    }

    @Test func aFailedRemovalIsNotForcedAndTheRecordClosesBehindIt() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.repo.run(["worktree", "lock", f.worktree.path])
        await #expect(throws: GitError.self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        // Still checked out, branch intact (with the WIP commit), nothing left pending.
        #expect(dirExists(f))
        let tip = try #require(try await branchTip(f))
        #expect(try await show(f, tip, "wip.txt") == "uncommitted\n")
        try await expectSettled(f)
        try await f.repo.run(["worktree", "unlock", f.worktree.path])
    }

    // MARK: missing or unreadable state

    @Test func aMissingDirectoryStillPinsTheTipBeforeTheBranchIsDeleted() async throws {
        let f = try await fixture(uncommitted: false)
        defer { f.repo.cleanup() }
        try FileManager.default.removeItem(atPath: f.worktree.path)
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        #expect(try await branchTip(f) == nil)
        let record = try #require(try records(f).first)
        #expect(record.phase == .retained)
        #expect(record.reclaim?.directoryPresent == false)
        #expect(record.reclaim?.removal == "registration pruned")
        #expect(try await recoveryRefs(f)[GitOperationJournal.recoveryRef(record.operationID, "tip")]
            == f.tipBefore)
        // The stale registration is gone, so the branch could be restored and checked out.
        let worktrees = try await f.repo.run(["worktree", "list", "--porcelain"]).stdout
        #expect(!worktrees.contains(f.worktree.branch))
    }

    @Test func aMissingDirectoryNeverDeletesAnotherOperationsJournalOrRefs() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        // An earlier reclaim retained its tip for the user.
        try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        let earlier = try #require(try records(f).first)
        let refsBefore = try await recoveryRefs(f)
        #expect(refsBefore.count == 2)

        // A second session's checkout vanishes; its reclaim runs against the same journal.
        let other = try await f.manager.create(
            for: .generate(), in: f.project, base: "main", slug: "other")
        try f.repo.write("other.txt", "other\n", in: other.path)
        try await f.manager.finalize(other, commit: .auto(message: "other work"))
        try FileManager.default.removeItem(atPath: other.path)

        // A third session's checkout is also gone, but its registration still holds an operation
        // (a MERGE_HEAD) and another stale one carries nothing: neither belongs to this reclaim.
        let stale = try await f.manager.create(
            for: .generate(), in: f.project, base: "main", slug: "stale")
        let staleAdmin = try #require(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: stale.path, commonDir: f.commonDir))
        try "\(f.tipBefore)\n".write(
            toFile: (staleAdmin as NSString).appendingPathComponent("MERGE_HEAD"), atomically: true,
            encoding: .utf8)
        try FileManager.default.removeItem(atPath: stale.path)
        let bystander = try await f.manager.create(
            for: .generate(), in: f.project, base: "main", slug: "bystander")
        let bystanderAdmin = try #require(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: bystander.path, commonDir: f.commonDir))
        try FileManager.default.removeItem(atPath: bystander.path)
        let otherAdmin = try #require(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: other.path, commonDir: f.commonDir))

        try await f.manager.reclaim(other, in: f.project, deletingBranch: true)

        #expect(!FileManager.default.fileExists(atPath: otherAdmin))  // only the matched one went
        #expect(FileManager.default.fileExists(
            atPath: (staleAdmin as NSString).appendingPathComponent("MERGE_HEAD")))
        #expect(FileManager.default.fileExists(atPath: bystanderAdmin))
        #expect(try await f.repo.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(stale.branch)"]).ok)

        let after = try records(f)
        #expect(after.contains { $0.operationID == earlier.operationID && $0.phase == .retained })
        #expect(after.count == 2)
        let refsAfter = try await recoveryRefs(f)
        for (ref, oid) in refsBefore { #expect(refsAfter[ref] == oid) }
        #expect(refsAfter.count == 3)  // the earlier two, plus the other session's tip
    }

    @Test func aMissingDirectoryWhoseRegistrationHoldsAnOperationIsNotPruned() async throws {
        let f = try await fixture(uncommitted: false)
        defer { f.repo.cleanup() }
        let admin = try #require(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: f.worktree.path, commonDir: f.commonDir))
        try FileManager.default.removeItem(atPath: f.worktree.path)
        try "\(f.tipBefore)\n".write(
            toFile: (admin as NSString).appendingPathComponent("MERGE_HEAD"), atomically: true,
            encoding: .utf8)

        await #expect(throws: GitOperationSafety.UnsafeCheckout.self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        #expect(FileManager.default.fileExists(atPath: admin))
        #expect(try await branchTip(f) == f.tipBefore)
        try await expectSettled(f)
    }

    /// macOS keeps its temp root behind `/var -> /private/var`: Git registers the real spelling,
    /// the caller holds the other, and the missing leaf cannot be canonicalised on its own.
    @Test func aMissingDirectoryIsMatchedAcrossASymlinkedParentInEitherSpelling() async throws {
        let f = try await fixture(uncommitted: false)
        defer { f.repo.cleanup() }
        let fm = FileManager.default
        let linkParent = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-link-\(UUID().uuidString)")
        try fm.createDirectory(atPath: linkParent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: linkParent) }
        let link = (linkParent as NSString).appendingPathComponent("link")
        try fm.createSymbolicLink(atPath: link, withDestinationPath: f.repo.container)
        let realPath = f.worktree.path
        try #require(realPath.hasPrefix(f.repo.container + "/"))
        let linked = link + realPath.dropFirst(f.repo.container.count)
        #expect(linked != realPath)

        let admin = try #require(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: realPath, commonDir: f.commonDir))
        try fm.removeItem(atPath: realPath)

        // The missing leaf is canonicalised through its existing prefix, to the spelling
        // `realpath` gives that prefix (`/private/var`, never the stripped `/var`).
        #expect(!fm.fileExists(atPath: linked))
        let prefix = (realPath as NSString).deletingLastPathComponent
        let resolvedPrefix = try #require(realpath(prefix, nil).map { p -> String in
            defer { free(p) }
            return String(cString: p)
        })
        let expected = (resolvedPrefix as NSString).appendingPathComponent(
            (realPath as NSString).lastPathComponent)
        #expect(GitOperationSafety.canonicalPathResolvingExistingPrefix(linked) == expected)
        #expect(GitOperationSafety.canonicalPathResolvingExistingPrefix(realPath) == expected)

        // The caller's spelling goes through the symlink; Git's pointer holds the real one.
        #expect(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: linked, commonDir: f.commonDir) == admin)
        // And the reverse: Git's pointer holds the symlinked spelling, the caller the real one.
        let pointer = (admin as NSString).appendingPathComponent("gitdir")
        let original = try String(contentsOfFile: pointer, encoding: .utf8)
        try "\(linked)/.git\n".write(toFile: pointer, atomically: true, encoding: .utf8)
        #expect(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: realPath, commonDir: f.commonDir) == admin)
        try original.write(toFile: pointer, atomically: true, encoding: .utf8)

        // A different missing path under the same symlink is not that registration.
        #expect(try GitOperationSafety.registeredAdminDirectory(
            forWorktree: (link as NSString).appendingPathComponent("repo/.nucleic/worktrees/nope"),
            commonDir: f.commonDir) == nil)

        // The whole reclaim, handed the symlinked spelling, prunes the registration and deletes
        // the branch after pinning its tip.
        let viaLink = Worktree(
            sessionID: f.worktree.sessionID, path: linked, branch: f.worktree.branch,
            baseSHA: f.worktree.baseSHA, createdAt: f.worktree.createdAt)
        try await f.manager.reclaim(viaLink, in: f.project, deletingBranch: true)
        #expect(try await branchTip(f) == nil)
        let record = try #require(try records(f).first)
        #expect(record.reclaim?.removal == "registration pruned")
        #expect(try await recoveryRefs(f)[GitOperationJournal.recoveryRef(record.operationID, "tip")]
            == f.tipBefore)
        #expect(!fm.fileExists(atPath: admin))
    }

    @Test func anUnreadableJournalEntryStopsTheReclaimBeforeAnythingIsTouched() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try FileManager.default.createDirectory(
            atPath: f.journal.directory, withIntermediateDirectories: true)
        let corrupt = (f.journal.directory as NSString).appendingPathComponent("gop-corrupt.json")
        try "{ not a record".write(toFile: corrupt, atomically: true, encoding: .utf8)

        await #expect(throws: GitOperationJournalError.self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        await #expect(throws: GitOperationJournalError.self) {
            try await f.manager.discard(f.worktree, in: f.project, force: true)
        }
        #expect(dirExists(f))
        #expect(try await branchTip(f) == f.tipBefore)  // not even a WIP commit
        #expect(try await recoveryRefs(f).isEmpty)
        #expect(FileManager.default.fileExists(atPath: corrupt))
        #expect(f.repo.read("wip.txt", in: f.worktree.path) == "uncommitted\n")
    }

    @Test func anUnlistableJournalDirectoryIsUnknownNotEmpty() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        // A file where the journal directory belongs: it exists but cannot be listed.
        try "not a directory".write(
            toFile: f.journal.directory, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        // A missing worktree changes nothing about that.
        try FileManager.default.removeItem(atPath: f.worktree.path)
        await #expect(throws: (any Error).self) {
            try await f.manager.reclaim(f.worktree, in: f.project, deletingBranch: true)
        }
        #expect(try await branchTip(f) == f.tipBefore)
        #expect(try await recoveryRefs(f).isEmpty)
    }

    @Test func aLiveOwnerOfARecordOnTheCheckoutBlocksTheReclaim() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        // An integration of this very worktree is running in another process.
        let identity = try #require(await GitOperationSafety.identity(of: f.worktree.path, git: f.repo.git))
        let started = Date()
        let lease = try f.journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion,
            operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: started, updatedAt: started,
            owner: .current, commonDir: f.commonDir,
            target: .init(checkout: identity, ref: "main", oidBefore: f.tipBefore, originalBranch: "main", originalHeadOID: f.tipBefore),
            source: .init(checkout: identity, branch: f.worktree.branch, oid: f.tipBefore),
            strategy: "merge", commitMessage: "m", stash: nil, resultOID: nil, resync: nil,
            phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: []))
        defer { lease.abandon() }
        await #expect(throws: GitOperationJournalError.self) {
            try await f.manager.reclaim(f.worktree, in: f.project)
        }
        #expect(dirExists(f))
        #expect(try await branchTip(f) == f.tipBefore)
    }

    // MARK: record compatibility

    @Test func aReclaimRecordRoundTripsAndAnOlderRecordHasNoReclaimState() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .reclaimRemoveIntent)
        let record = try #require(try records(f).first)
        let data = try GitOperationJournal.encode(record)
        let decoded = try GitOperationJournal.decode(data)
        #expect(decoded.reclaim == record.reclaim)
        #expect(decoded.operationID == record.operationID)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["reclaim"] = nil
        let stripped = try JSONSerialization.data(withJSONObject: object)
        let older = try GitOperationJournal.decode(stripped)
        #expect(older.reclaim == nil)
        #expect(older.schemaVersion == GitOperationRecord.currentSchemaVersion)
        // The integration reconciler never touches a reclaim record.
        let settlements = await GitOperationReconciler(git: f.repo.git).reconcileAll(in: f.journal)
        #expect(settlements.count == 1)
        if case .foreign = settlements[0] {} else { Issue.record("expected .foreign") }
        #expect(try records(f).count == 1)
    }
}
