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

    // MARK: rerere, existing no-op, trunk resync

    // MARK: legacy promotion worktrees are never reused or force-cleaned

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

    // MARK: unresolved promotions block, and recovery never guesses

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

    // MARK: pure pieces
}
