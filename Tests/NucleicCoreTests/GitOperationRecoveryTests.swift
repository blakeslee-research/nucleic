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
        // The other stash is the user's or the agent's own, made with their own git, not by the app: `stash push` through
        // the app's runner is refused unless it runs on the app's checked copy of the index (`GitRunner.stashIndexGate`).
        try plainGit(["stash", "push", "--include-untracked", "-m", "unrelated work"], in: f.repo.root)

        _ = await recover(f)
        let remaining = try await stashes(f)
        #expect(remaining.count == 1)
        #expect(remaining.first?.subject.hasSuffix("unrelated work") == true)
        #expect(f.repo.read("README.md") == "# test repo\nlocal wip\n")
        #expect(f.repo.read("scratch.txt") == "uncommitted\n")
        #expect(f.repo.read("other.txt") == nil)
        #expect(try records(f).isEmpty)
    }

    /// Plain git, as a user or an agent runs it (not the app's runner): `/usr/bin/env git` in `directory` with this test
    /// process's environment less the variables that name another repository or index, and an identity given by `-c` so
    /// that it does not depend on the machine's configuration. A hard wait bound; throws unless the exit status is 0.
    private func plainGit(_ arguments: [String], in directory: String, timeout: TimeInterval = 60) throws {
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"] { environment[key] = nil }
        let shown = "git " + arguments.joined(separator: " ")
        let outputPath = NSTemporaryDirectory() + "/plain-git-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: outputPath, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: outputPath) }
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: outputPath))
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=Plain Git", "-c", "user.email=plain@test.invalid"] + arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 5) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw GitError.commandFailed(command: shown, status: -1, stderr: "timed out after \(timeout) s")
        }
        guard process.terminationStatus == 0 else {
            let text = String(decoding: FileManager.default.contents(atPath: outputPath) ?? Data(), as: UTF8.self)
            throw GitError.commandFailed(command: shown, status: process.terminationStatus, stderr: text)
        }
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
        // The user's own conflicted merge in the root checkout: every step is the user's git, so plain git (the
        // profile refuses `commit -a`, plan 3.12.4; fixture rule of h3-round-6b "For the plan" 6; h3-int-3b E11).
        #expect(try await f.repo.plain(["checkout", "-b", "side"]) == 0)
        try f.repo.write("README.md", "side\n")
        #expect(try await f.repo.plain(["commit", "-am", "side"]) == 0)
        #expect(try await f.repo.plain(["checkout", "main"]) == 0)
        try f.repo.write("README.md", "main\n")
        #expect(try await f.repo.plain(["commit", "-am", "main"]) == 0)
        // Plain git: the user's own merge, not the app's (git's conflict exit status is 1).
        #expect(try await f.repo.plain(["merge", "side"]) == 1)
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

// MARK: - H3 journal fix: a record acts only on its own repository, and only with arguments of the app's own shapes

/// The journal lies in `<C>/nucleic-operations`, which an agent can write, so it can plant or edit a record at any time.
/// Recovery used to trust the content: a record planted in repository A that named repository B made recovery apply,
/// drop and pin in B. Now a record is acted on only when every repository it names is the one whose journal holds it and
/// every field is in the shape the app writes (`GitOperationRecordCheck`); any other record is reported like an
/// unreadable one (`.journalUnreadable`, "operations on this repository wait") and nothing runs. The honest kills above
/// all still recover as before; the last test here re-runs one through a full rejection cycle.
extension GitOperationRecoveryTests {
    /// What recovery could change in a repository, read without any git that writes: the index file's bytes, every ref
    /// with its object (the stash among them), the stash's reflog, and every file of the work tree outside `.git`.
    private struct RepositoryBytes: Equatable {
        var index: Data?
        var refs: String
        var stashLog: String
        var tree: [String: Data]
    }

    private func bytes(of repo: GitTestRepo) async throws -> RepositoryBytes {
        let fm = FileManager.default
        let index = fm.contents(atPath: (repo.root as NSString).appendingPathComponent(".git/index"))
        let refs = try await repo.git.checked(["for-each-ref", "--format=%(objectname) %(refname)"], in: repo.root)
        let stashLog = try await repo.run(["log", "-g", "--format=%H %gs", "refs/stash"]).stdout
        var tree: [String: Data] = [:]
        for path in try fm.subpathsOfDirectory(atPath: repo.root) where path != ".git" && !path.hasPrefix(".git/") {
            let full = (repo.root as NSString).appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: full, isDirectory: &isDirectory), !isDirectory.boolValue {
                tree[path] = fm.contents(atPath: full) ?? Data()
            }
        }
        return RepositoryBytes(index: index, refs: refs, stashLog: stashLog, tree: tree)
    }

    /// Writes `record` into `f`'s journal as an agent would: a plain file, no lock.
    private func plant(_ record: GitOperationRecord, in f: Fixture) throws {
        try FileManager.default.createDirectory(atPath: f.journal.directory, withIntermediateDirectories: true)
        try GitOperationJournal.encode(record).write(to: URL(fileURLWithPath: f.journal.recordPath(record.operationID)))
    }

    /// A `reclaim` record planted in A whose `commonDir` names B (its checkouts name a path that does not exist, so
    /// reclaim recovery falls back to running git in the record's `commonDir`), pinning a commit of B that no branch
    /// holds. Before: recovery ran `cat-file`, `for-each-ref` and `update-ref -m "nucleic recovery pin"
    /// refs/nucleic-recovery/<op>/tip <commit> ""` in B, creating a ref there, and showed a "branch retained" item. Now
    /// nothing runs in B (refs, index, stash and work tree byte for byte as before), the record stays in A's journal and is
    /// reported as needing attention (`.journalUnreadable`).
    /// Protects, in `GitOperationRecordCheck.repositoryRejection`, the identity comparison of the record's directories
    /// (`case .present(let identity): if identity != repository { return field }`) for `record.commonDir`.
    @Test func aRecordWhoseCommonDirectoryNamesAnotherRepositoryRunsNothingThere() async throws {
        let a = try await fixture(dirty: false)
        defer { a.repo.cleanup() }
        let b = try await fixture(dirty: false)
        defer { b.repo.cleanup() }
        // A commit of B that no branch holds: what a reclaim that deleted its branch keeps pinned.
        try await b.repo.git.checked(["checkout", "-q", "-b", "doomed"], in: b.repo.root)
        try b.repo.write("doomed.txt", "doomed\n")
        try await b.repo.git.checked(["add", "-A"], in: b.repo.root)
        try await b.repo.git.checked(["commit", "-q", "-m", "doomed"], in: b.repo.root)
        let orphan = try await b.repo.revParse("HEAD")
        try await b.repo.git.checked(["checkout", "-q", "main"], in: b.repo.root)
        try await b.repo.git.checked(["branch", "-D", "doomed"], in: b.repo.root)
        let before = try await bytes(of: b.repo)

        let op = GitOperationJournal.newOperationID()
        let gone = (a.repo.container as NSString).appendingPathComponent("gone")
        let checkout = GitOperationSafety.CheckoutIdentity(worktreePath: gone, gitDir: "", commonDir: a.commonDir)
        let now = Date()
        try plant(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: op,
            kind: GitOperationRecord.reclaimKind, createdAt: now, updatedAt: now, owner: .current,
            commonDir: b.commonDir,
            target: .init(
                checkout: checkout, ref: "refs/heads/doomed", oidBefore: orphan, originalBranch: nil,
                originalHeadOID: nil),
            source: .init(checkout: checkout, branch: "doomed", oid: orphan),
            strategy: "reclaim", commitMessage: "", stash: nil, resultOID: nil, resync: nil,
            phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil, history: [],
            reclaim: .init(
                flavor: .reclaim, step: .branchDeleted, repoRoot: gone, worktreePath: gone, branch: "doomed",
                deletesBranch: true, directoryPresent: false, branchTip: orphan,
                tipRef: GitOperationJournal.recoveryRef(op, "tip"), headOID: nil, headRef: nil,
                branchTipFinal: orphan, wipCommitted: false, removal: "removed", note: nil)), in: a)

        let result = await recover(a)
        #expect(result.items.map(\.kind) == [.journalUnreadable])
        #expect(result.recovered.isEmpty)
        #expect(try await bytes(of: b.repo) == before)
        #expect(try await b.repo.run(
            ["rev-parse", "--verify", "--quiet", GitOperationJournal.recoveryRef(op, "tip")]).ok == false)
        #expect(FileManager.default.fileExists(atPath: a.journal.recordPath(op)))
    }

    /// An integration record planted in A whose `commonDir` is A's own but whose target and source checkouts are B's
    /// root and B's session worktree, at B's interrupted state (B's own operation was killed after its stash receipt, and
    /// its record is gone from B's journal). Before: recovery probed B, applied B's stash into B's work tree by its object
    /// id, dropped the entry from B's stash list and completed. Now nothing runs in B (byte for byte as before, the
    /// user's changes stay in B's stash) and the record is reported as needing attention.
    /// Protects, in `GitOperationRecordCheck.repositoryRejection`, the resolution of each checkout path the record names
    /// (`HostGitLocationResolver.resolve(cwd: path, …)` and the `identity == repository` guard after it).
    @Test func aRecordWhoseCheckoutIsInAnotherRepositoryRunsNothingThere() async throws {
        let a = try await fixture(dirty: false)
        defer { a.repo.cleanup() }
        let b = try await fixture()
        defer { b.repo.cleanup() }
        try await crash(b, at: .stashReceipt)
        let interrupted = try #require(try records(b).first)
        #expect(interrupted.phase == .stashed)
        try FileManager.default.removeItem(atPath: b.journal.recordPath(interrupted.operationID))
        let before = try await bytes(of: b.repo)

        // Consistent in every shape the app writes: its own ID, its own pin name, its own label, A's common directory.
        let op = GitOperationJournal.newOperationID()
        var planted = interrupted
        planted.operationID = op
        planted.commonDir = a.commonDir
        planted.target.checkout.commonDir = a.commonDir
        planted.source.checkout.commonDir = a.commonDir
        planted.stash?.label = "nucleic-autoship \(op): set aside main changes before merge"
        planted.stash?.recoveryRef = GitOperationJournal.recoveryRef(op)
        try plant(planted, in: a)

        let result = await recover(a)
        #expect(result.items.map(\.kind) == [.journalUnreadable])
        #expect(result.recovered.isEmpty)
        #expect(try await bytes(of: b.repo) == before)
        #expect(b.repo.read("scratch.txt") == nil)
        #expect(FileManager.default.fileExists(atPath: a.journal.recordPath(op)))
    }

    /// An interrupted integration's own record (killed after its stash receipt), edited one field at a time into a shape
    /// the app never writes. Each is reported as needing attention and nothing runs: the stash and its pin stay, the
    /// user's changes are not applied. Put back, the honest record recovers exactly as before. Without the guarded line
    /// each edit was acted on (the restoration ran, or the record was settled as retained, needing a decision, or foreign).
    /// Protects, in `GitOperationRecordCheck.shapeRejection`: `stash.recoveryRef == recoveryRef(op)` (a ref outside the
    /// app's namespaces; another operation's pin), `isObjectID(stash.oid)` (a name, and capitals, which git accepts, V on
    /// 2.47.3), `isBranchName(record.source.branch)` (a leading dash; a rebase's recovery passes it to `rev-parse`),
    /// `isAbsolutePath(checkout.worktreePath)`, the `default: return "kind"` of the kind switch, and
    /// `integrateStrategies.contains(record.strategy)`.
    @Test func recordsOutsideTheShapesTheAppWritesAreNeverActedOn() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, at: .stashReceipt)
        let honest = try #require(try records(f).first)
        let oid = try #require(honest.stash?.oid)
        let path = f.journal.recordPath(honest.operationID)
        let pin = GitOperationJournal.recoveryRef(honest.operationID)
        let edits: [(String, (inout GitOperationRecord) -> Void)] = [
            ("a ref outside the app's namespaces", { $0.stash?.recoveryRef = "refs/heads/main" }),
            ("another operation's pin", { $0.stash?.recoveryRef = GitOperationJournal.recoveryRef("gop-0123") }),
            ("a name where an object id belongs", { $0.stash?.oid = "main" }),
            ("an object id in capitals", { $0.stash?.oid = oid.uppercased() }),
            ("a branch starting with a dash", { $0.source.branch = "--orphan" }),
            ("a checkout path that is not absolute", { $0.target.checkout.worktreePath = "-C" }),
            ("an unknown operation kind", { $0.kind = "transmogrify" }),
            ("an unknown strategy", { $0.strategy = "octopus" }),
        ]
        for (name, edit) in edits {
            var record = honest
            edit(&record)
            try GitOperationJournal.encode(record).write(to: URL(fileURLWithPath: path))
            let result = await recover(f)
            #expect(result.items.map(\.kind) == [.journalUnreadable], "\(name)")
            #expect(result.recovered.isEmpty, "\(name)")
            #expect(f.repo.read("scratch.txt") == nil, "\(name)")
            #expect(try await stashes(f).map(\.oid) == [oid], "\(name)")
            #expect(try await recoveryRefs(f) == [pin], "\(name)")
            #expect(try records(f).isEmpty, "\(name)")
        }

        try GitOperationJournal.encode(honest).write(to: URL(fileURLWithPath: path))
        _ = await recover(f)
        try await expectDirtRestoredAndSettled(f)
    }
}
