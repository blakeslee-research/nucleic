import Foundation
import Testing

@testable import NucleicCore

/// Incident D8 (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`): autoship's integration into the
/// user's target checkout is journaled, its stash is applied by exact OID and pinned until the
/// application is proven, and launch recovery finishes only what it can prove. Each "kill" is a
/// ``GitOperationSimulatedCrash`` at a checkpoint: the lease releases its lock and writes nothing,
/// so the repository and journal are left exactly as a SIGKILL there would leave them.
@Suite("Git operation recovery — journaled integrations, exact stashes")
struct GitOperationRecoveryTests {
    struct Fixture {
        let repo: GitTestRepo
        let manager: GitWorktreeManager
        let project: Project
        let worktree: Worktree
        let commonDir: String
        var journal: GitOperationJournal { GitOperationJournal(commonDir: commonDir) }
    }

    /// A repo whose session branch adds `feature.txt`, and whose root `main` checkout holds the
    /// user's uncommitted work: a tracked edit to README.md and an untracked `scratch.txt`.
    private func fixture(
        branchFiles: [String: String] = ["feature.txt": "feature\n"], dirty: Bool = true
    ) async throws -> Fixture {
        let repo = try await GitTestRepo()
        let manager = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "d8")
        for (path, contents) in branchFiles { try repo.write(path, contents, in: wt.path) }
        try await manager.finalize(wt, commit: .auto(message: "session work"))
        if dirty {
            try repo.write("README.md", "# test repo\nlocal wip\n")
            try repo.write("scratch.txt", "uncommitted\n")
        }
        let identity = try #require(await GitOperationSafety.identity(of: repo.root, git: repo.git))
        return Fixture(
            repo: repo, manager: manager, project: project, worktree: wt,
            commonDir: identity.commonDir)
    }

    private func crash(
        _ f: Fixture, at checkpoint: GitOperationCheckpoint, strategy: IntegrationStrategy = .merge
    ) async throws {
        GitOperationCrashInjection.arm(checkpoint, commonDir: f.commonDir)
        defer { GitOperationCrashInjection.disarm(commonDir: f.commonDir) }
        await #expect(throws: GitOperationSimulatedCrash(checkpoint: checkpoint)) {
            _ = try await f.manager.integrate(f.worktree, in: f.project, into: "main", strategy: strategy)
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

    private func stashes(_ f: Fixture) async throws -> [GitStashLedger.Entry] {
        try await GitStashLedger(git: f.repo.git).entries(in: f.repo.root)
    }

    private func recoveryRefs(_ f: Fixture) async throws -> [String] {
        try await f.repo.git.checked(
            ["for-each-ref", "--format=%(refname)", "refs/nucleic-recovery/"], in: f.repo.root)
            .split(separator: "\n").map(String.init)
    }

    private func status(_ f: Fixture) async throws -> String {
        try await f.repo.run(["status", "--porcelain"]).stdout
    }

    /// The user's work is back exactly once and nothing of the operation is left behind.
    private func expectDirtRestoredAndSettled(_ f: Fixture) async throws {
        #expect(f.repo.read("README.md") == "# test repo\nlocal wip\n")
        #expect(f.repo.read("scratch.txt") == "uncommitted\n")
        #expect(try await stashes(f).isEmpty)
        #expect(try await recoveryRefs(f).isEmpty)
        #expect(try records(f).isEmpty)
        let probe = await GitOperationSafety.probe(f.repo.root, git: f.repo.git)
        #expect(probe.isSettled)
    }

    // MARK: the uninterrupted path

    @Test func cleanIntegrationRestoresByOIDAndLeavesNoJournal() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        guard case .clean(_, let commit) = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .merge)
        else { Issue.record("expected a clean merge"); return }
        #expect(try await f.repo.revParse("HEAD") == commit)
        #expect(f.repo.read("feature.txt") == "feature\n")
        try await expectDirtRestoredAndSettled(f)
    }

    // MARK: kills at each phase

    @Test func killAfterIntentLeavesTheTreeAndClosesTheRecord() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await f.repo.revParse("HEAD")
        try await crash(f, at: .intent)
        #expect(try records(f).map(\.phase) == [.intent])
        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(try await f.repo.revParse("HEAD") == before)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterStashCreationFindsTheStashByLabel() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await f.repo.revParse("HEAD")
        try await crash(f, at: .stashCreated)
        // The stash exists but its OID was never journaled.
        let record = try #require(try records(f).first)
        #expect(record.phase == .stashIntent)
        #expect(record.stash?.oid == nil)
        #expect(try await stashes(f).count == 1)
        #expect(try await status(f).isEmpty)

        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered == [record.operationID])
        #expect(try await f.repo.revParse("HEAD") == before)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterStashReceiptRestoresThePinnedStash() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        let record = try #require(try records(f).first)
        #expect(record.phase == .stashed)
        let oid = try #require(record.stash?.oid)
        #expect(try await recoveryRefs(f) == [GitOperationJournal.recoveryRef(record.operationID)])
        #expect(try await f.repo.revParse(GitOperationJournal.recoveryRef(record.operationID)) == oid)

        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterCheckoutRestoresOnTheTarget() async throws {
        let f = try await fixture(dirty: false)
        defer { f.repo.cleanup() }
        // The root sits on another branch, so the integration checks `main` out there.
        try await f.repo.run(["checkout", "-b", "work"])
        try f.repo.write("README.md", "# test repo\nlocal wip\n")
        try f.repo.write("scratch.txt", "uncommitted\n")
        try await crash(f, at: .checkedOut)
        #expect(try records(f).first?.phase == .checkedOut)
        #expect(try await f.repo.run(["symbolic-ref", "--short", "HEAD"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines) == "main")

        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterMergeCommitProvesTheResultAndRestores() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await f.repo.revParse("HEAD")
        let source = try await f.repo.revParse(f.worktree.branch)
        try await crash(f, at: .integrationApplied)
        #expect(try records(f).first?.phase == .integrating)

        _ = await recover(f)
        #expect(try await f.repo.revParse("HEAD^1") == before)
        #expect(try await f.repo.revParse("HEAD^2") == source)
        #expect(f.repo.read("feature.txt") == "feature\n")
        try await expectDirtRestoredAndSettled(f)
    }

    /// The wedge from the incident: a kill with the merge stopped on a conflict left MERGE_HEAD,
    /// and every later ship into the target failed. Recovery proves the stopped merge is this
    /// operation's, aborts it, and restores the stash; the next ship runs normally.
    @Test func killDuringConflictedMergeIsAbortedAndUnwedgesTheTarget() async throws {
        let f = try await fixture(branchFiles: ["shared.txt": "branch\n"], dirty: false)
        defer { f.repo.cleanup() }
        try f.repo.write("shared.txt", "main\n")
        try await f.repo.run(["add", "-A"])
        try await f.repo.run(["commit", "-m", "main edits shared"])
        let before = try await f.repo.revParse("HEAD")
        try f.repo.write("README.md", "# test repo\nlocal wip\n")
        try f.repo.write("scratch.txt", "uncommitted\n")

        try await crash(f, at: .integrationApplied)
        let gitDir = try #require(await GitOperationSafety.identity(of: f.repo.root, git: f.repo.git)).gitDir
        #expect(FileManager.default.fileExists(atPath: (gitDir as NSString).appendingPathComponent("MERGE_HEAD")))

        _ = await recover(f)
        #expect(!FileManager.default.fileExists(atPath: (gitDir as NSString).appendingPathComponent("MERGE_HEAD")))
        #expect(try await f.repo.revParse("HEAD") == before)
        try await expectDirtRestoredAndSettled(f)

        // Not wedged: the next ship reports the conflict instead of failing on MERGE_HEAD.
        guard case .conflicted = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .merge)
        else { Issue.record("expected the conflict to be reported"); return }
        try await expectDirtRestoredAndSettled(f)
    }

    /// `merge --squash` sets no MERGE_HEAD: only the journal (plus SQUASH_MSG naming the source)
    /// proves the staged changes are the operation's.
    @Test func killAfterSquashStagedIsRolledBackFromTheJournal() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await f.repo.revParse("HEAD")
        try await crash(f, at: .squashStaged, strategy: .squash)
        let gitDir = try #require(await GitOperationSafety.identity(of: f.repo.root, git: f.repo.git)).gitDir
        #expect(FileManager.default.fileExists(atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG")))
        #expect(!FileManager.default.fileExists(atPath: (gitDir as NSString).appendingPathComponent("MERGE_HEAD")))
        let blocked = await GitOperationSafety.probe(f.repo.root, git: f.repo.git)
        #expect(blocked.blockers.contains(.squashPending))

        _ = await recover(f)
        #expect(try await f.repo.revParse("HEAD") == before)
        #expect(f.repo.read("feature.txt") == nil)
        #expect(!FileManager.default.fileExists(atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG")))
        try await expectDirtRestoredAndSettled(f)

        guard case .clean = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .squash)
        else { Issue.record("expected the retried squash to land"); return }
        #expect(f.repo.read("feature.txt") == "feature\n")
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterSquashCommitProvesTheResult() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await f.repo.revParse("HEAD")
        try await crash(f, at: .integrationApplied, strategy: .squash)
        _ = await recover(f)
        #expect(try await f.repo.revParse("HEAD^1") == before)
        #expect(f.repo.read("feature.txt") == "feature\n")
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterRebaseFastForwardProvesTheResult() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .integrationApplied, strategy: .rebase)
        _ = await recover(f)
        #expect(try await f.repo.revParse("HEAD") == (try await f.repo.revParse(f.worktree.branch)))
        #expect(f.repo.read("feature.txt") == "feature\n")
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterResultReceiptRestores() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .resultReceipt)
        let record = try #require(try records(f).first)
        #expect(record.phase == .integrated)
        #expect(record.resultOID == (try await f.repo.revParse("HEAD")))
        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }

    /// The apply ran but its receipt did not: recovery proves the tree already holds the stash's
    /// content and only drops the entry — it never applies a second time.
    @Test func killAfterStashApplyNeverAppliesTwice() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashApplied)
        #expect(try records(f).first?.phase == .restoring)
        #expect(try await stashes(f).count == 1)
        #expect(f.repo.read("README.md") == "# test repo\nlocal wip\n")

        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func killAfterCompletionOnlyRemovesTheRecord() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .completed)
        #expect(try records(f).first?.phase == .completed)
        let head = try await f.repo.revParse("HEAD")
        _ = await recover(f)
        #expect(try await f.repo.revParse("HEAD") == head)
        try await expectDirtRestoredAndSettled(f)
    }

    // MARK: ambiguity and interference

    /// A stash pushed after ours shifts it to `stash@{1}`; recovery applies and drops ours by OID
    /// and leaves the other one alone.
    @Test func unrelatedLaterStashIsLeftAlone() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        try f.repo.write("other.txt", "someone else\n")
        try await f.repo.run(["stash", "push", "--include-untracked", "-m", "unrelated work"])

        _ = await recover(f)
        let remaining = try await stashes(f)
        #expect(remaining.count == 1)
        #expect(remaining.first?.subject.hasSuffix("unrelated work") == true)
        #expect(f.repo.read("README.md") == "# test repo\nlocal wip\n")
        #expect(f.repo.read("scratch.txt") == "uncommitted\n")
        #expect(f.repo.read("other.txt") == nil)
        #expect(try records(f).isEmpty)
    }

    /// Someone moved the target after the stash: applying would be a guess, so recovery asks,
    /// keeps the stash pinned, blocks further ships into that checkout, and stays put when run
    /// again.
    @Test func changedTargetOIDStopsRecoveryAndAsks() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        let oid = try #require(try records(f).first?.stash?.oid)
        try f.repo.write("elsewhere.txt", "moved\n")
        try await f.repo.run(["add", "-A"])
        try await f.repo.run(["commit", "-m", "someone else moved main"])

        for _ in 0..<2 {
            let result = await recover(f)
            #expect(result.items.map(\.kind) == [.needsDecision])
            #expect(result.items.first?.stashOID == oid)
            #expect(try await stashes(f).map(\.oid) == [oid])
            #expect(try await recoveryRefs(f).count == 1)
            #expect(f.repo.read("scratch.txt") == nil)
        }
        await #expect(throws: GitOperationJournalError.self) {
            _ = try await f.manager.integrate(f.worktree, in: f.project, into: "main", strategy: .merge)
        }

        // Acknowledged, it stops blocking; the stash and its pin stay as evidence.
        let record = try #require(try records(f).first)
        let lease = try #require(try f.journal.claim(record.operationID))
        try lease.update { $0.acknowledgedAt = Date() }
        lease.finish()
        guard case .clean = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .merge)
        else { Issue.record("expected the ship to proceed after acknowledgement"); return }
        #expect(try await stashes(f).map(\.oid) == [oid])
        #expect((await recover(f)).items.isEmpty)
    }

    /// Set-aside changes that would conflict with what was merged are not applied (no markers,
    /// no hard reset): the stash stays, entry and pin, and the user is told.
    @Test func conflictingRestorationRetainsTheStash() async throws {
        let f = try await fixture(branchFiles: ["README.md": "# test repo\nbranch line\n"])
        defer { f.repo.cleanup() }
        guard case .clean = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .merge)
        else { Issue.record("expected the merge to land"); return }
        #expect(f.repo.read("README.md") == "# test repo\nbranch line\n")
        #expect(try await status(f).isEmpty)
        let record = try #require(try records(f).first)
        #expect(record.phase == .retained)
        let oid = try #require(record.stash?.oid)
        #expect(try await stashes(f).map(\.oid) == [oid])
        #expect(try await recoveryRefs(f).count == 1)
        // The user's bytes, intact in the stash.
        #expect(try await f.repo.git.checked(["show", "\(oid):README.md"], in: f.repo.root)
            == "# test repo\nlocal wip")
        #expect(try await f.repo.git.checked(["show", "\(oid)^3:scratch.txt"], in: f.repo.root)
            == "uncommitted")

        let result = await recover(f)
        #expect(result.items.map(\.kind) == [.stashRetained])
        // Retained is not blocking.
        let probe = await GitOperationSafety.probe(f.repo.root, git: f.repo.git)
        #expect(probe.isSettled)
    }

    @Test func untrackedCollisionRetainsTheStashWithoutPartialApply() async throws {
        let f = try await fixture(branchFiles: ["scratch.txt": "from branch\n"])
        defer { f.repo.cleanup() }
        guard case .clean = try await f.manager.integrate(
            f.worktree, in: f.project, into: "main", strategy: .squash)
        else { Issue.record("expected the squash to land"); return }
        #expect(f.repo.read("scratch.txt") == "from branch\n")
        // Not even the non-colliding README edit was applied: the stash is all-or-nothing.
        #expect(f.repo.read("README.md") == "# test repo\n")
        #expect(try await status(f).isEmpty)
        #expect(try records(f).first?.phase == .retained)
        #expect(try await stashes(f).count == 1)
    }

    @Test func launchRecoveryRunTwiceIsIdempotent() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashApplied)
        let first = await recover(f)
        #expect(first.recovered.count == 1)
        let second = await recover(f)
        #expect(second.recovered.isEmpty)
        #expect(second.items.isEmpty)
        try await expectDirtRestoredAndSettled(f)
    }

    @Test func liveOwnerIsNotRecovered() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        let record = try #require(try records(f).first)
        // Another process (here: another lease) owns it — recovery must not touch it.
        let held = try #require(try f.journal.claim(record.operationID))
        let settlements = await GitOperationReconciler(git: f.repo.git).reconcileAll(in: f.journal)
        guard case .ownedElsewhere = try #require(settlements.first) else {
            Issue.record("expected ownedElsewhere, got \(settlements)")
            return
        }
        #expect(f.repo.read("scratch.txt") == nil)
        held.abandon()
        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }

    // MARK: safety probe

    @Test func integrationRefusesATargetMidMerge() async throws {
        let f = try await fixture(branchFiles: ["feature.txt": "feature\n"], dirty: false)
        defer { f.repo.cleanup() }
        // The user's own conflicted merge in the root checkout.
        try await f.repo.run(["checkout", "-b", "side"])
        try f.repo.write("README.md", "side\n")
        try await f.repo.run(["commit", "-am", "side"])
        try await f.repo.run(["checkout", "main"])
        try f.repo.write("README.md", "main\n")
        try await f.repo.run(["commit", "-am", "main"])
        _ = try await f.repo.run(["merge", "side"])
        let markers = f.repo.read("README.md")

        await #expect(throws: GitOperationSafety.UnsafeCheckout.self) {
            _ = try await f.manager.integrate(f.worktree, in: f.project, into: "main", strategy: .merge)
        }
        #expect(f.repo.read("README.md") == markers)
        #expect(try await stashes(f).isEmpty)
        #expect(try records(f).isEmpty)
    }

    @Test func probeResolvesLinkedWorktreeGitDirs() async throws {
        let f = try await fixture(dirty: false)
        defer { f.repo.cleanup() }
        let probe = await GitOperationSafety.probe(f.worktree.path, git: f.repo.git)
        let identity = try #require(probe.identity)
        #expect(identity.commonDir == f.commonDir)
        #expect(identity.gitDir.hasPrefix(f.commonDir + "/worktrees/"))
        #expect(probe.isSettled)
        // A merge marker in the *linked* worktree's own git dir is seen.
        try "0000000000000000000000000000000000000000\n".write(
            toFile: (identity.gitDir as NSString).appendingPathComponent("MERGE_HEAD"),
            atomically: true, encoding: .utf8)
        let blocked = await GitOperationSafety.probe(f.worktree.path, git: f.repo.git)
        #expect(blocked.blockers.contains(.operationInProgress("merge")))
    }

    @Test func probeFailsClosedOnUnreadableAndSequencerState() async throws {
        let f = try await fixture(dirty: false)
        defer { f.repo.cleanup() }
        let notARepo = (f.repo.container as NSString).appendingPathComponent("plain")
        try FileManager.default.createDirectory(atPath: notARepo, withIntermediateDirectories: true)
        let unreadable = await GitOperationSafety.probe(notARepo, git: f.repo.git)
        #expect(!unreadable.isSettled)
        #expect(unreadable.blockers.contains { if case .unreadable = $0 { return true }; return false })

        try FileManager.default.createDirectory(
            atPath: (f.commonDir as NSString).appendingPathComponent("sequencer"),
            withIntermediateDirectories: true)
        let sequenced = await GitOperationSafety.probe(f.repo.root, git: f.repo.git)
        #expect(sequenced.blockers.contains(.sequencerInProgress))
    }

    @Test func journalOfANewerSchemaIsNeverActedOn() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        let record = try #require(try records(f).first)
        var newer = record
        newer.schemaVersion = GitOperationRecord.currentSchemaVersion + 1
        try GitOperationJournal.encode(newer).write(
            to: URL(fileURLWithPath: f.journal.recordPath(record.operationID)))
        let result = await recover(f)
        #expect(result.items.map(\.kind) == [.journalUnreadable])
        #expect(f.repo.read("scratch.txt") == nil)
        #expect(try await stashes(f).count == 1)
    }
}
