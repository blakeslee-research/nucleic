import Foundation
import Testing

@testable import NucleicCore

/// Incident D9 (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`): a promotion used to run `merge
/// --squash` / `checkout <trunk> -- files` / `commit` / `reset --hard` in the user's root checkout
/// whenever the root sat on `base`, and force-cleaned a reused `.nucleic/promote` worktree
/// otherwise — without looking at what either held. Now every promotion is a journaled
/// transaction in a private worktree, published by compare-and-swap (or a coordinated
/// fast-forward of the checkout that holds `base`), and refuses a holder that is dirty, mid-
/// operation or unreadable before anything is touched. Each "kill" is a
/// ``GitOperationSimulatedCrash`` at a checkpoint: the lease releases its lock and writes
/// nothing, exactly as a SIGKILL there would leave the repository and journal.
@Suite("Nvrsion promotion safety — journaled, isolated, fail-closed (D9)")
struct NvrsionPromotionSafetyTests {
    typealias Flavor = GitOperationRecord.PromotionState.Flavor
    let trunkBranch = "nucleic/trunk"

    struct Fixture {
        let repo: GitTestRepo
        let trunk: NvrsionTrunk
        let trunkPath: String
        let commonDir: String
        let a: SessionID
        var journal: GitOperationJournal { GitOperationJournal(commonDir: commonDir) }
        var promotionsDir: String {
            ((repo.root as NSString).appendingPathComponent(".nucleic") as NSString)
                .appendingPathComponent("promotions")
        }
    }

    /// A repo whose trunk holds `a.txt` landed by session `a`. `baseFiles` are committed on main
    /// before the trunk forks; `parked` leaves the root on `feature` (so `main` is held nowhere).
    private func fixture(
        parked: Bool = false, land: Bool = true, baseFiles: [String: String] = [:]
    ) async throws -> Fixture {
        let repo = try await GitTestRepo()
        for (name, text) in baseFiles { try repo.write(name, text) }
        if !baseFiles.isEmpty {
            try await repo.run(["add", "-A"])
            try await repo.run(["commit", "-m", "base files"])
        }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let a = SessionID.generate()
        if land {
            try repo.write("a.txt", "from A\n", in: trunkPath)
            _ = await trunk.land(trunkPath: trunkPath, session: a, paths: ["a.txt"], message: "A")
        }
        if parked { try await repo.run(["checkout", "-b", "feature"]) }
        let identity = try #require(await GitOperationSafety.identity(of: repo.root, git: repo.git))
        return Fixture(
            repo: repo, trunk: trunk, trunkPath: trunkPath, commonDir: identity.commonDir, a: a)
    }

    // MARK: drivers

    private func promote(_ f: Fixture, message: String = "promote") async -> NvrPromoteResult {
        await f.trunk.promote(
            root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
            message: message)
    }

    private func promoteSession(_ f: Fixture) async -> NvrPromoteResult {
        await f.trunk.promoteSession(
            root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
            session: f.a, message: "promote A")
    }

    private func promoteToBranch(_ f: Fixture, branch: String = "nucleic/promote-a")
        async -> NvrPromoteToBranchResult
    {
        await f.trunk.promoteSessionToBranch(
            root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
            session: f.a, branchName: branch, message: "promote A for PR")
    }

    /// The crash-seam entry: throws what a kill would leave instead of folding it into `.failed`.
    private func runJournaled(_ f: Fixture, _ flavor: Flavor) async throws {
        switch flavor {
        case .trunk:
            _ = try await f.trunk.promoteJournaled(
                root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
                message: "promote")
        case .session:
            _ = try await f.trunk.promoteSessionJournaled(
                root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
                session: f.a, message: "promote A")
        case .branch:
            _ = try await f.trunk.promoteSessionToBranchJournaled(
                root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch, base: "main",
                session: f.a, branchName: "nucleic/promote-a", message: "promote A for PR")
        }
    }

    private func crash(_ f: Fixture, _ flavor: Flavor, at checkpoint: GitOperationCheckpoint) async throws {
        GitOperationCrashInjection.arm(checkpoint, commonDir: f.commonDir)
        defer { GitOperationCrashInjection.disarm(commonDir: f.commonDir) }
        await #expect(throws: GitOperationSimulatedCrash(checkpoint: checkpoint)) {
            try await runJournaled(f, flavor)
        }
    }

    private func recover(_ f: Fixture) async -> GitRecoveryScanner.Result {
        await GitRecoveryScanner.scan(repositories: [f.repo.root], git: f.repo.git)
    }

    // MARK: observers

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

    private func workspaces(_ f: Fixture) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: f.promotionsDir)) ?? []).sorted()
    }

    private func registeredWorktrees(_ f: Fixture) async throws -> [String] {
        try await f.repo.git.checked(["worktree", "list", "--porcelain"], in: f.repo.root)
            .split(separator: "\n").filter { $0.hasPrefix("worktree ") }.map(String.init)
    }

    private func tip(_ f: Fixture, _ ref: String = "refs/heads/main") async throws -> String {
        try await f.repo.revParse(ref)
    }

    private func branchTip(_ f: Fixture, _ ref: String) async throws -> String? {
        let r = try await f.repo.run(["rev-parse", "--verify", "--quiet", ref])
        return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// Everything a user could lose in `dir`: HEAD, the index, the working tree's tracked content.
    private func snapshot(_ f: Fixture, in dir: String? = nil) async throws -> String {
        let cwd = dir ?? f.repo.root
        let head = try await f.repo.run(["rev-parse", "HEAD"], in: cwd).stdout
        let status = try await f.repo.run(["status", "--porcelain=v1", "--untracked-files=all"], in: cwd).stdout
        let diff = try await f.repo.run(["diff", "HEAD"], in: cwd).stdout
        let cached = try await f.repo.run(["diff", "--cached"], in: cwd).stdout
        let files = try FileManager.default.contentsOfDirectory(atPath: cwd).filter { $0 != ".git" && $0 != ".nucleic" }
            .sorted().map { name -> String in
                let text = try? String(contentsOfFile: (cwd as NSString).appendingPathComponent(name), encoding: .utf8)
                return "\(name)=\(text ?? "<dir>")"
            }
        return [head, status, diff, cached, files.joined(separator: "\n")].joined(separator: "\n--\n")
    }

    /// Nothing of a promotion is left: no record, no pin, no private worktree, no registration.
    private func expectSettled(_ f: Fixture, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try records(f).isEmpty, sourceLocation: sourceLocation)
        #expect(try await recoveryRefs(f).isEmpty, sourceLocation: sourceLocation)
        #expect(workspaces(f).isEmpty, sourceLocation: sourceLocation)
        #expect(try await registeredWorktrees(f).allSatisfy { !$0.contains("/promotions/") },
                sourceLocation: sourceLocation)
    }

    /// A refusal: `.failed` naming `reason`, nothing published, nothing left behind.
    private func expectRefusal(
        _ f: Fixture, _ result: NvrPromoteResult, mentions reason: String, baseBefore: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        guard case .failed(let why) = result else {
            Issue.record("expected a refusal, got \(result)", sourceLocation: sourceLocation); return
        }
        #expect(why.contains(reason), "refusal was: \(why)", sourceLocation: sourceLocation)
        #expect(try await tip(f) == baseBefore, sourceLocation: sourceLocation)
        try await expectSettled(f, sourceLocation: sourceLocation)
    }

    private func commitInWorkspace(_ f: Fixture, _ tx: GitPromotionTransaction, file: String) async throws -> String {
        try f.repo.write(file, "built\n", in: tx.workspacePath)
        try await f.repo.run(["add", "-A"], in: tx.workspacePath)
        try await f.repo.run(["commit", "-m", "built"], in: tx.workspacePath)
        return try await f.repo.revParse("HEAD", in: tx.workspacePath)
    }

    private func beginRequest(_ f: Fixture, flavor: Flavor = .trunk) -> GitPromotion.Request {
        GitPromotion.Request(
            flavor: flavor, root: f.repo.root, trunkPath: f.trunkPath, trunkBranch: trunkBranch,
            base: "main", workspaceParent: f.promotionsDir)
    }

    // MARK: the uninterrupted paths

    @Test func promoteOnARootHoldingBaseFastForwardsTheRootAndLeavesNothing() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await tip(f)
        guard case .promoted(let sha) = await promote(f) else { Issue.record("expected .promoted"); return }
        #expect(try await tip(f) == sha)
        #expect(try await f.repo.revParse("HEAD") == sha)
        #expect(f.repo.read("a.txt") == "from A\n")
        #expect(try await f.repo.run(["status", "--porcelain", "--untracked-files=no"]).stdout.isEmpty)
        #expect(try await f.repo.revParse("\(sha)^") == before)
        try await expectSettled(f)
        // The trunk was resynced onto the new base: a second promotion has nothing to do.
        #expect(await promote(f) == .nothingToPromote)
        try await expectSettled(f)
    }

    @Test func promoteWithTheRootParkedOffBaseAdvancesBaseAndTouchesNoCheckout() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        try f.repo.write("scratch.txt", "mine\n")
        let rootBefore = try await snapshot(f)
        guard case .promoted(let sha) = await promote(f) else { Issue.record("expected .promoted"); return }
        #expect(try await tip(f) == sha)
        #expect(try await snapshot(f) == rootBefore)
        #expect(try await f.repo.run(["rev-parse", "--abbrev-ref", "HEAD"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines) == "feature")
        try await expectSettled(f)
    }

    @Test func promoteSessionOnARootHoldingBaseFastForwardsIt() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        guard case .promoted(let sha) = await promoteSession(f) else { Issue.record("expected .promoted"); return }
        #expect(try await tip(f) == sha)
        #expect(try await f.repo.revParse("HEAD") == sha)
        #expect(f.repo.read("a.txt") == "from A\n")
        let body = try await f.repo.run(["log", "-1", "--format=%B", "main"]).stdout
        #expect(body.contains("Nucleic-Promote: 1"))
        #expect(body.contains("Nucleic-Session: \(f.a.rawValue)"))
        try await expectSettled(f)
        #expect(await promoteSession(f) == .nothingToPromote)
    }

    @Test func promoteSessionToBranchLeavesBaseAloneAndNoWorkspace() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await tip(f)
        guard case .promoted(let branch, let sha) = await promoteToBranch(f) else {
            Issue.record("expected .promoted"); return
        }
        #expect(try await tip(f) == before)
        #expect(try await tip(f, "refs/heads/\(branch)") == sha)
        #expect(try await f.repo.run(["show", "\(branch):a.txt"]).stdout == "from A\n")
        try await expectSettled(f)
        // A retry resets the (promotion-output-only) branch rather than refusing.
        guard case .promoted = await promoteToBranch(f) else { Issue.record("retry should succeed"); return }
        try await expectSettled(f)
    }

    @Test func nothingToPromoteCreatesNoWorkspaceAndNoRecord() async throws {
        let f = try await fixture(land: false)
        defer { f.repo.cleanup() }
        #expect(await promote(f) == .nothingToPromote)
        #expect(await promoteSession(f) == .nothingToPromote)
        #expect(await promoteToBranch(f) == .nothingToPromote)
        #expect(!FileManager.default.fileExists(atPath: f.promotionsDir))
        #expect(try await branchTip(f, "refs/heads/nucleic/promote-a") == nil)
        try await expectSettled(f)
    }

    // MARK: refusals — the user's checkout is untouched

    @Test func dirtyTrackedFileInTheRootRefusesAndSurvives() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try f.repo.write("README.md", "# my uncommitted edit\n")
        let before = try await tip(f)
        let snap = try await snapshot(f)
        try await expectRefusal(f, await promote(f), mentions: "uncommitted", baseBefore: before)
        try await expectRefusal(f, await promoteSession(f), mentions: "uncommitted", baseBefore: before)
        #expect(try await snapshot(f) == snap)
        #expect(f.repo.read("README.md") == "# my uncommitted edit\n")
    }

    @Test func stagedChangesInTheRootRefuseAndStayStaged() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try f.repo.write("staged.txt", "new\n")
        try f.repo.write("README.md", "# staged edit\n")
        try await f.repo.run(["add", "staged.txt", "README.md"])
        let before = try await tip(f)
        let snap = try await snapshot(f)
        try await expectRefusal(f, await promote(f), mentions: "uncommitted", baseBefore: before)
        #expect(try await snapshot(f) == snap)
        #expect(try await f.repo.run(["diff", "--cached", "--name-only"]).stdout == "README.md\nstaged.txt\n")
    }

    @Test func untrackedFilesThatDoNotCollideDoNotBlockAndAreKept() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try f.repo.write("editor-scratch.txt", "notes\n")
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted"); return }
        #expect(f.repo.read("editor-scratch.txt") == "notes\n")
        #expect(f.repo.read("a.txt") == "from A\n")
        try await expectSettled(f)
    }

    @Test func anUntrackedFileTheFastForwardWouldOverwriteRefusesAndIsKept() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try f.repo.write("a.txt", "my own a.txt, untracked\n")
        let before = try await tip(f)
        let snap = try await snapshot(f)
        let result = await promote(f)
        try await expectRefusal(f, result, mentions: "untracked", baseBefore: before)
        if case .failed(let why) = result { #expect(why.contains("a.txt")) }
        #expect(try await snapshot(f) == snap)
        #expect(f.repo.read("a.txt") == "my own a.txt, untracked\n")
        // Once the file is out of the way the same promotion goes through.
        try FileManager.default.removeItem(atPath: (f.repo.root as NSString).appendingPathComponent("a.txt"))
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted"); return }
    }

    @Test func aRootMidMergeRefusesBeforeTouchingAnything() async throws {
        let f = try await fixture(baseFiles: ["f.txt": "base\n"])
        defer { f.repo.cleanup() }
        // The user's own git makes the conflicted merge (plain git: the app's profile refuses `commit -a`, and runs a
        // non-fast-forward merge only on its checked copy of the index).
        #expect(try await f.repo.plain(["checkout", "-b", "other"]) == 0)
        try f.repo.write("f.txt", "other\n")
        #expect(try await f.repo.plain(["commit", "-am", "other"]) == 0)
        #expect(try await f.repo.plain(["checkout", "main"]) == 0)
        try f.repo.write("f.txt", "main\n")
        #expect(try await f.repo.plain(["commit", "-am", "main"]) == 0)
        let merge = try await f.repo.plain(["merge", "other"])
        #expect(merge != 0)
        #expect(FileManager.default.fileExists(atPath: (f.commonDir as NSString).appendingPathComponent("MERGE_HEAD")))
        let before = try await tip(f)
        let snap = try await snapshot(f)
        try await expectRefusal(f, await promote(f), mentions: "in progress", baseBefore: before)
        try await expectRefusal(f, await promoteSession(f), mentions: "in progress", baseBefore: before)
        #expect(try await snapshot(f) == snap)
        #expect(FileManager.default.fileExists(atPath: (f.commonDir as NSString).appendingPathComponent("MERGE_HEAD")))
    }

    @Test func aRootMidRebaseOfBaseRefusesEvenThoughHeadIsDetached() async throws {
        let f = try await fixture(baseFiles: ["f.txt": "base\n"])
        defer { f.repo.cleanup() }
        // The user's own git makes the stopped rebase (plain git, as in the merge test above).
        #expect(try await f.repo.plain(["checkout", "-b", "topic"]) == 0)
        try f.repo.write("f.txt", "topic\n")
        #expect(try await f.repo.plain(["commit", "-am", "topic"]) == 0)
        #expect(try await f.repo.plain(["checkout", "main"]) == 0)
        try f.repo.write("f.txt", "main\n")
        #expect(try await f.repo.plain(["commit", "-am", "main"]) == 0)
        let rebase = try await f.repo.plain(["rebase", "topic"])
        #expect(rebase != 0)
        // `git worktree list` shows the root as detached: only the rebase state names `main`.
        let listed = try await GitPromotionSafety.worktrees(in: f.repo.root, git: f.repo.git)
        #expect(listed.first(where: { $0.path.hasSuffix("/repo") })?.branch == nil)
        let before = try await tip(f)
        let snap = try await snapshot(f)
        try await expectRefusal(f, await promote(f), mentions: "rebase", baseBefore: before)
        try await expectRefusal(f, await promoteSession(f), mentions: "rebase", baseBefore: before)
        #expect(try await snapshot(f) == snap)
    }

    @Test func baseHeldByAnotherWorktreeIsFastForwardedThere() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let other = (f.repo.container as NSString).appendingPathComponent("other")
        try await f.repo.run(["worktree", "add", other, "main"])
        try f.repo.write("mine.txt", "untracked in the holder\n", in: other)
        guard case .promoted(let sha) = await promote(f) else { Issue.record("expected .promoted"); return }
        #expect(try await tip(f) == sha)
        #expect(try await f.repo.revParse("HEAD", in: other) == sha)
        #expect(f.repo.read("a.txt", in: other) == "from A\n")
        #expect(f.repo.read("mine.txt", in: other) == "untracked in the holder\n")
        #expect(try await f.repo.run(["status", "--porcelain", "--untracked-files=no"], in: other).stdout.isEmpty)
        try await expectSettled(f)
    }

    @Test func aDirtyWorktreeThatHoldsBaseRefusesAndIsUntouched() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let other = (f.repo.container as NSString).appendingPathComponent("other")
        try await f.repo.run(["worktree", "add", other, "main"])
        try f.repo.write("README.md", "# held and dirty\n", in: other)
        let before = try await tip(f)
        let snap = try await snapshot(f, in: other)
        try await expectRefusal(f, await promote(f), mentions: "uncommitted", baseBefore: before)
        try await expectRefusal(f, await promoteSession(f), mentions: "uncommitted", baseBefore: before)
        #expect(try await snapshot(f, in: other) == snap)
    }

    @Test func aFailedCommitLeavesTheRootAndBaseExactlyAsTheyWere() async throws {
        // Hooks no longer run for app git (host-git plan, H3), so the commit fails through an
        // `index.lock` another git holds in the trunk's own git directory: the trunk's per-edit
        // commit stages through part K0's checked index copy, which refuses with `locked`.
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let pointer = try String(
            contentsOfFile: (f.trunkPath as NSString).appendingPathComponent(".git"), encoding: .utf8)
        let gitdir = try #require(pointer.split(separator: "\n").first.flatMap { line -> String? in
            line.hasPrefix("gitdir: ") ? String(line.dropFirst("gitdir: ".count)) : nil
        })
        let adminDir = gitdir.hasPrefix("/") ? gitdir : (f.trunkPath as NSString).appendingPathComponent(gitdir)
        let lock = (adminDir as NSString).appendingPathComponent("index.lock")
        try "held by another git\n".write(toFile: lock, atomically: false, encoding: .utf8)
        let before = try await tip(f)
        let trunkBefore = try await tip(f, "refs/heads/\(trunkBranch)")
        let snap = try await snapshot(f)
        try f.repo.write("b.txt", "from A, never committed\n", in: f.trunkPath)
        let capture = HostGitLogCapture()
        let result = await HostGitNotices.$testCapture.withValue(capture) {
            await f.trunk.land(trunkPath: f.trunkPath, session: f.a, paths: ["b.txt"], message: "B")
        }
        // The held lock is what refused: K0's refusal, not git's own failure or an earlier one.
        #expect(result == .failed("another git process holds index.lock"))
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.index.refused repo=") && $0.line.hasSuffix(" reason=locked")
        })
        #expect(try await tip(f) == before)
        #expect(try await tip(f, "refs/heads/\(trunkBranch)") == trunkBefore)
        #expect(try await snapshot(f) == snap)
        #expect(try String(contentsOfFile: lock, encoding: .utf8) == "held by another git\n")
        #expect(f.repo.read("b.txt") == nil)
    }

    @Test func aFailedPromotionCommitLeavesTheRootAndBaseExactlyAsTheyWere() async throws {
        // The commit in the promotion's private worktree cannot be failed from outside (its admin
        // directory does not exist before `begin`, and no hook runs), so the seam fails it as a git
        // commit that exits 1 would, after the squash merge and before anything is advanced.
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let adminRoot = (f.commonDir as NSString).appendingPathComponent("worktrees")
        func adminDirectories() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: adminRoot)) ?? []).sorted()
        }
        let before = try await tip(f)
        let trunkBefore = try await tip(f, "refs/heads/\(trunkBranch)")
        let snap = try await snapshot(f)
        let adminBefore = adminDirectories()
        let worktreesBefore = try await registeredWorktrees(f)

        let whole = await NvrsionTrunk.$testFailsPromotionCommit.withValue(true) { await promote(f) }
        let session = await NvrsionTrunk.$testFailsPromotionCommit.withValue(true) { await promoteSession(f) }
        let toBranch = await NvrsionTrunk.$testFailsPromotionCommit.withValue(true) { await promoteToBranch(f) }

        // Each stopped at the injected failure, not at an earlier refusal.
        for (label, result) in [("promote", whole), ("promoteSession", session)] {
            guard case .failed(let why) = result else {
                Issue.record("\(label): expected .failed, got \(result)"); continue
            }
            #expect(why == "injected promotion commit failure", "\(label) failed with: \(why)")
        }
        guard case .failed(let branchWhy) = toBranch else {
            Issue.record("promoteSessionToBranch: expected .failed, got \(toBranch)"); return
        }
        #expect(branchWhy == "injected promotion commit failure", "promoteSessionToBranch failed with: \(branchWhy)")

        #expect(try await tip(f) == before)
        #expect(try await tip(f, "refs/heads/\(trunkBranch)") == trunkBefore)
        #expect(try await snapshot(f) == snap)
        // No private worktree, registration or admin directory of a promotion is left, and the
        // journal holds no unfinished operation.
        #expect(workspaces(f).isEmpty)
        #expect(try await registeredWorktrees(f) == worktreesBefore)
        #expect(adminDirectories() == adminBefore)
        #expect(try await recoveryRefs(f).isEmpty)
        #expect(try records(f).filter { $0.phase != .completed }.isEmpty)
        #expect(try records(f).isEmpty)
        // With the seam off, the same promotion goes through from the state the failures left.
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted afterwards"); return }
        try await expectSettled(f)
    }

    // MARK: rerere, existing no-op, trunk resync

    /// Round 6d (delta review 6, R6-2): the runner pins `rerere.enabled=false` on every call, because git records and
    /// replays conflict resolutions whenever `rr-cache/` exists and writes `preimage`, `postimage` and `thisimage` by name
    /// below it (through a link an agent could plant there). So a resolution the user's own git recorded is NOT replayed
    /// by the app's squash (before this round it was, and the promotion shipped it): the conflict is reported as a
    /// conflict, nothing is published, and nothing below `rr-cache` is written or changed. The user's own git keeps its
    /// records. The resolution the user made by hand stays on the user's scratch branch; no app path ships it.
    @Test func aRecordedResolutionIsNotReplayedBySquashAndNothingIsWrittenBelowRrCache() async throws {
        let f = try await fixture(land: false, baseFiles: ["f.txt": "base\n"])
        defer { f.repo.cleanup() }
        // The user's own git sets rerere up and records the resolution (plain git: `commit -a` is refused in the profile,
        // and the merge is the user's); the landing and the promotion are the app's.
        #expect(try await f.repo.plain(["config", "rerere.enabled", "true"]) == 0)
        #expect(try await f.repo.plain(["config", "rerere.autoUpdate", "true"]) == 0)
        try f.repo.write("f.txt", "trunk\n", in: f.trunkPath)
        _ = await f.trunk.land(trunkPath: f.trunkPath, session: f.a, paths: ["f.txt"], message: "trunk edit")
        try f.repo.write("f.txt", "main\n")
        #expect(try await f.repo.plain(["commit", "-am", "main edit"]) == 0)
        // Record a resolution of exactly this conflict on a scratch branch.
        #expect(try await f.repo.plain(["checkout", "-b", "scratch"]) == 0)
        let merge = try await f.repo.plain(["merge", trunkBranch])
        #expect(merge != 0)
        try f.repo.write("f.txt", "resolved\n")
        #expect(try await f.repo.plain(["add", "f.txt"]) == 0)
        #expect(try await f.repo.plain(["commit", "-m", "resolve"]) == 0)
        #expect(try await f.repo.plain(["checkout", "main"]) == 0)
        // Every entry below `rr-cache` with its bytes: the user's own recording must be there, and stay as it is.
        func rrCache() -> [String] {
            let root = f.commonDir + "/rr-cache"
            let names = (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? []
            return names.sorted().map { name -> String in
                let bytes = try? Data(contentsOf: URL(fileURLWithPath: root + "/" + name))
                return "\(name)=\(bytes.map { "\($0.count):" + $0.base64EncodedString() } ?? "<dir>")"
            }
        }
        let recorded = rrCache()
        #expect(recorded.contains { $0.contains("/postimage=") }, "the user's git recorded the resolution")
        let baseBefore = try await tip(f)
        let result = await promote(f)
        // Not replayed: the squash conflicts on f.txt, as it would with no recording.
        guard case .conflicted(let files) = result else {
            Issue.record("expected .conflicted (rerere is pinned off), got \(result)"); return
        }
        #expect(files == ["f.txt"])
        #expect(try await tip(f) == baseBefore)
        #expect(try await f.repo.run(["show", "main:f.txt"]).stdout == "main\n")
        // Nothing was recorded or replayed below `rr-cache`: the same entries with the same bytes.
        #expect(rrCache() == recorded)
        try await expectSettled(f)
    }

    @Test func promoteDoesNotAbortATrunkThatIsMidMerge() async throws {
        let f = try await fixture(land: false, baseFiles: ["f.txt": "base\n"])
        defer { f.repo.cleanup() }
        try f.repo.write("f.txt", "trunk\n", in: f.trunkPath)
        _ = await f.trunk.land(trunkPath: f.trunkPath, session: f.a, paths: ["f.txt"], message: "trunk edit")
        // The user's own git leaves the trunk mid-merge (plain git, as in the tests above).
        #expect(try await f.repo.plain(["checkout", "-b", "side"]) == 0)
        try f.repo.write("f.txt", "side\n")
        #expect(try await f.repo.plain(["commit", "-am", "side"]) == 0)
        #expect(try await f.repo.plain(["checkout", "main"]) == 0)
        let merge = try await f.repo.plain(["merge", "side"], in: f.trunkPath)
        #expect(merge != 0)
        let trunkSnap = try await snapshot(f, in: f.trunkPath)
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted"); return }
        // The trunk's own half-finished merge is not ours to resolve or abort.
        #expect(try await f.repo.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: f.trunkPath).ok)
        #expect(try await snapshot(f, in: f.trunkPath) == trunkSnap)
    }

    // MARK: legacy promotion worktrees are never reused or force-cleaned

    @Test func aDirtyLegacyPromoteWorktreeIsLeftAloneAndNotReused() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let legacy = ((f.repo.root as NSString).appendingPathComponent(".nucleic") as NSString)
            .appendingPathComponent("promote")
        try await f.repo.run(["worktree", "add", "--detach", legacy, "main"])
        try f.repo.write("README.md", "# edited in the old promote tree\n", in: legacy)
        try f.repo.write("junk.txt", "untracked residue\n", in: legacy)
        let snap = try await snapshot(f, in: legacy)
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted"); return }
        #expect(try await snapshot(f, in: legacy) == snap)
        try await expectSettled(f)
    }

    @Test func aDirtyLegacyPromoteBranchWorktreeHoldingTheBranchFailsClosed() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let legacy = ((f.repo.root as NSString).appendingPathComponent(".nucleic") as NSString)
            .appendingPathComponent("promote-branch")
        try await f.repo.run(["worktree", "add", "-b", "nucleic/promote-a", legacy, "main"])
        try f.repo.write("junk.txt", "untracked residue\n", in: legacy)
        let snap = try await snapshot(f, in: legacy)
        guard case .failed(let why) = await promoteToBranch(f) else { Issue.record("expected a refusal"); return }
        #expect(why.contains("checked out"), "refusal was: \(why)")
        #expect(try await snapshot(f, in: legacy) == snap)
        try await expectSettled(f)
    }

    @Test func aCleanLegacyPromoteBranchWorktreeIsAdoptedWithoutForce() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let legacy = ((f.repo.root as NSString).appendingPathComponent(".nucleic") as NSString)
            .appendingPathComponent("promote-branch")
        try await f.repo.run(["worktree", "add", "-b", "nucleic/promote-a", legacy, "main"])
        guard case .promoted = await promoteToBranch(f) else { Issue.record("expected .promoted"); return }
        #expect(!FileManager.default.fileExists(atPath: legacy))
        try await expectSettled(f)
    }

    // MARK: the promotion branch is only reset when nothing is lost

    @Test func aBranchHoldingSomeoneElsesCommitsIsNotReset() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await f.repo.run(["branch", "nucleic/promote-a", "main"])
        try await f.repo.run(["checkout", "nucleic/promote-a"])
        try f.repo.write("mine.txt", "my fix on the PR branch\n")
        try await f.repo.run(["add", "mine.txt"])
        try await f.repo.run(["commit", "-m", "my fix"])
        try await f.repo.run(["checkout", "main"])
        let tipBefore = try await tip(f, "refs/heads/nucleic/promote-a")
        guard case .failed(let why) = await promoteToBranch(f) else { Issue.record("expected a refusal"); return }
        #expect(why.contains("holds commits"), "refusal was: \(why)")
        #expect(try await tip(f, "refs/heads/nucleic/promote-a") == tipBefore)
        try await expectSettled(f)
        // The same commits reachable from a remote-tracking ref are safe to reset past.
        try await f.repo.run(["update-ref", "refs/remotes/origin/nucleic/promote-a", tipBefore])
        guard case .promoted = await promoteToBranch(f) else { Issue.record("expected .promoted"); return }
    }

    // MARK: compare-and-swap

    @Test func baseMovingUnderAParkedPromotionIsCaughtAndNothingIsPublished() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let tx = try await GitPromotion(git: f.repo.git).begin(beginRequest(f))
        let built = try await commitInWorkspace(f, tx, file: "b.txt")
        try await tx.recordCommit(built)
        // Someone else advances main first.
        let moved = try await f.repo.git.checked(
            ["commit-tree", "-p", tx.baseOID, "-m", "elsewhere", "\(tx.baseOID)^{tree}"], in: f.repo.root)
        try await f.repo.run(["update-ref", "refs/heads/main", moved, tx.baseOID])
        do {
            try await tx.publish()
            Issue.record("publish must refuse a moved base")
        } catch let error as GitPromotionError {
            guard case .baseMoved(_, let expected, let actual) = error else {
                Issue.record("wrong refusal: \(error)"); return
            }
            #expect(expected == tx.baseOID)
            #expect(actual == moved)
        }
        #expect(try await tx.finish() == .completed)
        #expect(try await tip(f) == moved)
        try await expectSettled(f)
    }

    @Test func baseMovingUnderARootThatHoldsItIsCaughtToo() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let tx = try await GitPromotion(git: f.repo.git).begin(beginRequest(f))
        let built = try await commitInWorkspace(f, tx, file: "b.txt")
        try await tx.recordCommit(built)
        try f.repo.write("hand.txt", "hand commit in the root\n")
        try await f.repo.run(["add", "hand.txt"])
        try await f.repo.run(["commit", "-m", "hand commit"])
        let handTip = try await tip(f)
        do {
            try await tx.publish()
            Issue.record("publish must refuse a moved base")
        } catch let error as GitPromotionError {
            guard case .baseMoved = error else { Issue.record("wrong refusal: \(error)"); return }
        }
        #expect(try await tx.finish() == .completed)
        #expect(try await tip(f) == handTip)
        #expect(try await f.repo.revParse("HEAD") == handTip)
        #expect(f.repo.read("b.txt") == nil)
        try await expectSettled(f)
    }

    @Test func aHolderThatAppearsAfterTheIntentRefusesTheRefUpdate() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let tx = try await GitPromotion(git: f.repo.git).begin(beginRequest(f))
        let built = try await commitInWorkspace(f, tx, file: "b.txt")
        try await tx.recordCommit(built)
        let before = try await tip(f)
        try await f.repo.run(["checkout", "main"])  // the user parks the root on base meanwhile
        do {
            try await tx.publish()
            Issue.record("publish must refuse a holder that appeared")
        } catch let error as GitPromotionError {
            guard case .holderChanged = error else { Issue.record("wrong refusal: \(error)"); return }
        }
        #expect(try await tx.finish() == .completed)
        #expect(try await tip(f) == before)
    }

    // MARK: crash at every boundary

    struct CrashCase: Sendable, CustomTestStringConvertible {
        var flavor: Flavor
        var checkpoint: GitOperationCheckpoint
        var parked: Bool
        var testDescription: String { "\(flavor.rawValue) @ \(checkpoint.rawValue)\(parked ? " (parked)" : " (root on base)")" }
    }

    static let publishingCheckpoints: [GitOperationCheckpoint] = [
        .promoteIntent, .promoteWorkspace, .promoteCommitBuilt, .promoteCommitted,
        .promotePublishIntent, .promotePublished, .promoteCleanup, .promoteWorkspaceRemoved,
        .promoteConcluded,
    ]

    static let crashCases: [CrashCase] = {
        var out: [CrashCase] = []
        for flavor in [Flavor.trunk, .session] {
            for checkpoint in publishingCheckpoints {
                for parked in [false, true] {
                    out.append(CrashCase(flavor: flavor, checkpoint: checkpoint, parked: parked))
                }
            }
        }
        return out
    }()

    @Test(arguments: crashCases)
    func aKillAtEachBoundaryIsFinishedByRecoveryAndNeverLosesOrDoublesTheWork(_ c: CrashCase) async throws {
        let f = try await fixture(parked: c.parked)
        defer { f.repo.cleanup() }
        let before = try await tip(f)
        try await crash(f, c.flavor, at: c.checkpoint)

        let published: Set<GitOperationCheckpoint> = [
            .promotePublished, .promoteCleanup, .promoteWorkspaceRemoved, .promoteConcluded,
        ]
        let isPublished = published.contains(c.checkpoint)
        let hasWorkspace: Set<GitOperationCheckpoint> = [
            .promoteWorkspace, .promoteCommitBuilt, .promoteCommitted, .promotePublishIntent,
            .promotePublished, .promoteCleanup,
        ]
        let commitPinned: Set<GitOperationCheckpoint> = [
            .promoteCommitted, .promotePublishIntent, .promotePublished, .promoteCleanup,
            .promoteWorkspaceRemoved,  // `promoteConcluded` is crossed after the pins are released
        ]
        let expectedStep: [GitOperationCheckpoint: GitOperationRecord.PromotionState.Step] = [
            .promoteIntent: .intent, .promoteWorkspace: .workspaceIntent,
            .promoteCommitBuilt: .workspace, .promoteCommitted: .committed,
            .promotePublishIntent: .publishIntent, .promotePublished: .publishIntent,
            .promoteCleanup: .published, .promoteWorkspaceRemoved: .published,
            .promoteConcluded: .published,
        ]

        // The interrupted state is what the checkpoint says it is.
        let interim = try records(f)
        #expect(interim.count == 1)
        let p = try #require(interim.first?.promotion)
        #expect(p.flavor == c.flavor)
        #expect(p.step == expectedStep[c.checkpoint])
        #expect(p.baseOID == before)
        #expect(!workspaces(f).isEmpty == hasWorkspace.contains(c.checkpoint))
        #expect(try await recoveryRefs(f).isEmpty == !commitPinned.contains(c.checkpoint))
        if commitPinned.contains(c.checkpoint) {
            #expect(try await recoveryRefs(f).values.contains(try #require(p.commitOID)))
        }
        let tipInterim = try await tip(f)
        #expect((tipInterim != before) == isPublished)
        // A live-or-dead record for this ref blocks the checkout it names, until settled.
        if !c.parked {
            let rootPath = GitOperationSafety.canonicalPath(f.repo.root)
            #expect(try #require(interim.first).blocks(checkoutPath: rootPath))
        }

        // Launch recovery finishes it from what the repository proves.
        let result = await recover(f)
        #expect(result.items.isEmpty)
        #expect(result.recovered.count == 1)
        try await expectSettled(f)
        #expect(try await tip(f) == tipInterim)  // recovery never publishes
        if !c.parked {
            // The root is exactly consistent with whatever main became: no half-applied tree.
            #expect(try await f.repo.run(["status", "--porcelain", "--untracked-files=no"]).stdout.isEmpty)
            #expect(try await f.repo.revParse("HEAD") == tipInterim)
        }
        // Recovery twice is a no-op.
        let again = await recover(f)
        #expect(again.items.isEmpty)
        #expect(again.recovered.isEmpty)

        // The work converges: shipped once if it was shipped, otherwise now.
        switch c.flavor {
        case .trunk:
            let retry = await promote(f)
            if isPublished { #expect(retry == .nothingToPromote) } else {
                guard case .promoted = retry else { Issue.record("retry should promote, got \(retry)"); return }
            }
        case .session:
            let retry = await promoteSession(f)
            if isPublished { #expect(retry == .nothingToPromote) } else {
                guard case .promoted = retry else { Issue.record("retry should promote, got \(retry)"); return }
            }
        case .branch:
            break
        }
        try await expectSettled(f)
    }

    static let branchCheckpoints: [GitOperationCheckpoint] = [
        .promoteIntent, .promotePinned, .promoteWorkspace, .promoteCommitBuilt, .promoteCommitted,
        .promoteCleanup, .promoteWorkspaceRemoved, .promoteConcluded,
    ]

    @Test(arguments: branchCheckpoints)
    func aKillDuringABranchPromotionIsFinishedAndKeepsTheBranchUsable(_ checkpoint: GitOperationCheckpoint) async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        // A first promotion leaves promotion-output-only commits on the branch (so the retry has a
        // prior tip to pin, which `promotePinned` needs).
        guard case .promoted = await promoteToBranch(f) else { Issue.record("seed promote failed"); return }
        let baseBefore = try await tip(f)
        try await crash(f, .branch, at: checkpoint)
        let interim = try records(f)
        #expect(interim.count == 1)
        #expect(try #require(interim.first).promotion?.flavor == .branch)
        if checkpoint == .promoteIntent || checkpoint == .promotePinned || checkpoint == .promoteWorkspace {
            // Nothing has built yet; the branch may be reset but the prior tip is pinned.
            #expect(try await recoveryRefs(f).isEmpty == (checkpoint == .promoteIntent))
        }
        let result = await recover(f)
        #expect(result.items.isEmpty)
        try await expectSettled(f)
        #expect(try await tip(f) == baseBefore)  // a branch promotion never moves base
        // The branch is usable again whatever state the kill left it in.
        guard case .promoted(let branch, let sha) = await promoteToBranch(f) else {
            Issue.record("a later promotion must succeed"); return
        }
        #expect(try await tip(f, "refs/heads/\(branch)") == sha)
        try await expectSettled(f)
    }

    // MARK: unresolved promotions block, and recovery never guesses

    @Test func aPublishedCommitThatLeftBaseNeedsADecisionAndBlocksFurtherPromotions() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let before = try await tip(f)
        try await crash(f, .trunk, at: .promoteCleanup)  // published, receipt written, cleanup not run
        let published = try await tip(f)
        #expect(published != before)
        // Someone rewinds main: the pinned commit is now the only place the promotion lives.
        try await f.repo.run(["update-ref", "refs/heads/main", before, published])

        let result = await recover(f)
        let item = try #require(result.items.first)
        #expect(item.kind == .needsDecision)
        #expect(item.targetRef == "refs/heads/main")
        #expect(item.tipOID == published)
        let record = try #require(try records(f).first)
        #expect(record.phase == .needsAttention)
        // Evidence kept: the pin and the private worktree.
        #expect(try await recoveryRefs(f).values.contains(published))
        #expect(!workspaces(f).isEmpty)

        // New promotions onto main wait.
        let blocked = await promote(f)
        guard case .failed(let why) = blocked else { Issue.record("expected a refusal, got \(blocked)"); return }
        #expect(why.contains(record.operationID), "refusal was: \(why)")
        #expect(try await tip(f) == before)

        // After the user acknowledges it, promotions resume; the evidence stays.
        let lease = try #require(try f.journal.claim(record.operationID))
        try lease.update { $0.acknowledgedAt = Date() }
        lease.finish()
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted after the acknowledgement"); return }
        #expect(try await recoveryRefs(f).values.contains(published))
    }

    @Test func aHolderLeftWithTrackedChangesAfterAKillIsNotTouchedAndNeedsADecision() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        let before = try await tip(f)
        try await crash(f, .trunk, at: .promotePublishIntent)
        // Whatever the interrupted fast-forward left in the tracked tree cannot be told from the
        // user's own edit: recovery must not "clean" it.
        try f.repo.write("README.md", "# half-updated or edited, who knows\n")
        let snap = try await snapshot(f)
        let result = await recover(f)
        let item = try #require(result.items.first)
        #expect(item.kind == .needsDecision)
        #expect(try await snapshot(f) == snap)
        #expect(try await tip(f) == before)
        #expect(try records(f).first?.phase == .needsAttention)
        #expect(!workspaces(f).isEmpty)
        #expect(try await recoveryRefs(f).count == 1)
    }

    @Test func aLiveOwnerBlocksANewPromotionAndIsNotSettledUnderIt() async throws {
        let f = try await fixture(parked: true)
        defer { f.repo.cleanup() }
        let tx = try await GitPromotion(git: f.repo.git).begin(beginRequest(f))
        // A second promotion while the first is in flight (as another process would be).
        let blocked = await promote(f)
        guard case .failed(let why) = blocked else { Issue.record("expected a refusal, got \(blocked)"); return }
        #expect(why.contains(tx.operationID), "refusal was: \(why)")
        #expect(tx.lease.isHeld)
        #expect(try await tx.finish() == .completed)
        guard case .promoted = await promote(f) else { Issue.record("expected .promoted once the first ended"); return }
    }

    @Test func promoteRecordsAreForeignToTheIntegrationReconcilerAndBlockTheHolder() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, .trunk, at: .promoteCommitted)
        let before = try records(f)
        let settled = await GitOperationReconciler(git: f.repo.git).reconcileAll(in: f.journal)
        #expect(settled.count == 1)
        if case .foreign = try #require(settled.first) {} else { Issue.record("expected .foreign") }
        #expect(try records(f) == before)
        let rootPath = GitOperationSafety.canonicalPath(f.repo.root)
        #expect(before[0].blocks(checkoutPath: rootPath))
        // The scanner's integration pass reports nothing for it; the promotion pass settles it.
        let result = await recover(f)
        #expect(result.items.isEmpty)
        try await expectSettled(f)
    }

    // MARK: pure pieces

    @Test func worktreeListParsingKeepsBranchesDetachedBareLockedAndPrunable() {
        let text = """
            worktree /r/repo
            HEAD 1111111111111111111111111111111111111111
            branch refs/heads/main

            worktree /r/detached
            HEAD 2222222222222222222222222222222222222222
            detached

            worktree /r/gone
            HEAD 3333333333333333333333333333333333333333
            branch refs/heads/feature
            locked reason here
            prunable gitdir file points to non-existent location

            worktree /r/bare.git
            bare

            """
        let entries = GitPromotionSafety.parseWorktrees(text)
        #expect(entries.map(\.path) == ["/r/repo", "/r/detached", "/r/gone", "/r/bare.git"])
        #expect(entries[0].branch == "refs/heads/main")
        #expect(entries[1].branch == nil)
        #expect(entries[2].isLocked && entries[2].isPrunable)
        #expect(entries[3].isBare)
        #expect(GitPromotionSafety.holders(of: "refs/heads/main", in: entries).map(\.path) == ["/r/repo"])
    }

    @Test func untrackedOverwriteRefusalsListTheirPaths() {
        let stderr = """
            error: The following untracked working tree files would be overwritten by merge:
            \ta.txt
            \tdir/b.txt
            Please move or remove them before you merge.
            Aborting
            """
        #expect(GitPromotionSafety.untrackedOverwritten(in: stderr) == ["a.txt", "dir/b.txt"])
        #expect(GitPromotionSafety.untrackedOverwritten(in: "fatal: Not possible to fast-forward, aborting.") == nil)
    }

    @Test func aPromotionRecordRoundTripsAndOlderRecordsStillDecode() async throws {
        let f = try await fixture()
        defer { f.repo.cleanup() }
        try await crash(f, .trunk, at: .promoteCommitted)
        let record = try #require(try records(f).first)
        let decoded = try GitOperationJournal.decode(GitOperationJournal.encode(record))
        #expect(decoded.promotion == record.promotion)
        #expect(decoded.operationID == record.operationID)
        #expect(decoded.kind == GitOperationRecord.promoteKind)
        // A record written before D9 has no `promotion` key.
        var object = try #require(
            JSONSerialization.jsonObject(with: GitOperationJournal.encode(record)) as? [String: Any])
        object["promotion"] = nil
        let old = try GitOperationJournal.decode(JSONSerialization.data(withJSONObject: object))
        #expect(old.promotion == nil)
        #expect(old.schemaVersion == GitOperationRecord.currentSchemaVersion)
        _ = await recover(f)
    }
}
