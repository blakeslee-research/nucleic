import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@testable import HydrangeaConvergence

/// Live project convergence, phase 1: the follower's Git rules against real repositories.
///
/// The fixture stands in for what `applyFollowedPinObjects` leaves behind — the writer's objects
/// indexed into the holder, no ref moved, no file touched — by fetching a scratch ref that keeps
/// the writer's snapshot trees reachable. Everything after that is the production follower.
@Suite("Project convergence follower", .serialized, .localGitTransport)
struct ProjectConvergenceFollowerTests {
    private let writer = "origin-device"

    /// The writer's root checkout as a pin plus its three objects, and the objects fetched into
    /// `holder`, exactly what the follower expects to find.
    private func snapshot(
        of origin: GitTestRepo, into holder: GitTestRepo, branch: String = "main"
    ) async throws -> (HydrangeaMaterializationPin, HydrangeaPinnedCheckoutObjects) {
        let tip = try await origin.revParse("HEAD")
        let scratch = (origin.container as NSString).appendingPathComponent("scratch.index")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
        try await origin.git.checked(["read-tree", "HEAD"], in: origin.root, env: env)
        try await origin.git.checked(["add", "-A"], in: origin.root, env: env)
        let wtTree = try await origin.git.checked(["write-tree"], in: origin.root, env: env)
        let idxTree = try await origin.git.checked(["write-tree"], in: origin.root)
        // Keep both trees reachable from one scratch ref so a fetch carries them across.
        let wtCommit = try await origin.git.checked(
            ["commit-tree", wtTree, "-p", tip, "-m", "wt"], in: origin.root)
        let carrier = try await origin.git.checked(
            ["commit-tree", idxTree, "-p", wtCommit, "-m", "idx"], in: origin.root)
        try await origin.git.checked(["update-ref", "refs/test/carrier", carrier], in: origin.root)
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "refs/test/carrier:refs/test/carrier"],
            in: holder.root)

        let uuid = UUID()
        let head = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .history, writerDeviceID: writer, manifestID: "h",
            ownerGeneration: 1, snapshotSeq: 1)
        let root = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: writer,
            manifestID: "r", ownerGeneration: 1, snapshotSeq: 1)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: uuid, history: head, rootCheckout: root,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/\(branch)", tipSHA: tip)],
            headBranch: branch, headTipSHA: tip)
        return (pin, HydrangeaPinnedCheckoutObjects(
            branchTipSHA: tip, worktreeTreeSHA: wtTree, indexTreeSHA: idxTree))
    }

    /// A holder cloned from the origin, as a materialized copy starts out.
    private func holder(of origin: GitTestRepo) async throws -> GitTestRepo {
        let holder = try await GitTestRepo()
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "main:refs/test/origin-main"], in: holder.root)
        try await holder.git.checked(["reset", "--hard", "refs/test/origin-main"], in: holder.root)
        return holder
    }

    @Test("fast-forwards the root branch and replays staged, unstaged and untracked state")
    func replaysWriterCheckout() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        try origin.write("committed.txt", "landed\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "landed on origin"])
        try origin.write("staged.txt", "staged\n")
        try await origin.run(["add", "staged.txt"])
        try origin.write("README.md", "# edited, unstaged\n")
        try origin.write("untracked.txt", "untracked\n")

        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: true)

        #expect(report.refs["refs/heads/main"] == .fastForwarded)
        #expect(report.root == .replayed(backupRef: nil))
        #expect(try await holder.revParse("main") == objects.branchTipSHA)
        #expect(holder.read("committed.txt") == "landed\n")
        #expect(holder.read("README.md") == "# edited, unstaged\n")
        #expect(holder.read("untracked.txt") == "untracked\n")
        let staged = try await holder.git.checked(
            ["diff", "--cached", "--name-only"], in: holder.root)
        #expect(staged == "staged.txt")

        // Following the same pin again is a no-op, and the marker stops it reading as local work.
        let again = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: true)
        #expect(again.root == .alreadyConverged)
    }

    @Test("backs up local work before the writer's checkout replaces it")
    func backsUpLocalWork() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        try origin.write("README.md", "# origin's version\n")
        try holder.write("README.md", "# holder's version\n")
        try holder.write("holder-only.txt", "local\n")

        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: true)

        guard case .replayed(let backupRef?) = report.root else {
            Issue.record("expected a backed-up replay, got \(report.root)")
            return
        }
        #expect(backupRef.hasPrefix(ProjectConvergenceFollower.backupRefPrefix))
        #expect(holder.read("README.md") == "# origin's version\n")
        #expect(holder.read("holder-only.txt") == nil)
        let backedUp = try await holder.git.checked(
            ["show", "\(backupRef):README.md"], in: holder.root)
        #expect(backedUp == "# holder's version")
        let backedUpExtra = try await holder.git.checked(
            ["show", "\(backupRef):holder-only.txt"], in: holder.root)
        #expect(backedUpExtra == "local")
    }

    @Test("never rewrites a diverged branch; parks the writer's tip instead")
    func parksDivergence() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        try origin.write("a.txt", "origin\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "origin side"])
        try holder.write("b.txt", "holder\n")
        try await holder.run(["add", "-A"])
        try await holder.run(["commit", "--allow-empty", "-m", "holder side"])
        let holderTip = try await holder.revParse("main")

        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: true)

        guard case .diverged(let parked)? = report.refs["refs/heads/main"] else {
            Issue.record("expected divergence, got \(String(describing: report.refs))")
            return
        }
        #expect(try await holder.revParse(parked) == objects.branchTipSHA)
        #expect(try await holder.revParse("main") == holderTip)
        if case .deferred = report.root {} else {
            Issue.record("a diverged root must not be replayed, got \(report.root)")
        }
    }

    // MARK: h3-sdk-fix-6-r2

    /// Review sdk-3 F-2: the holder's `refs/heads/feature` is a symbolic ref to `main` (an agent writes the file). The
    /// writer's `feature` is ahead of what it resolves to, so the follower's compare-and-swap `update-ref` runs: it is
    /// `--no-deref`, and the runner's step 5b refuses a named ref that is a symbolic ref, so the follow fails and `main`
    /// stays where it was. Fails before: `update-ref refs/heads/feature <tip> <main's tip>` moved `main` (E, 2.47.3).
    @Test("a branch that is a symbolic ref to another never moves the other branch")
    func aSymbolicBranchNeverMovesTheOtherBranch() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let mainBefore = try await holder.revParse("main")

        try await origin.run(["checkout", "-q", "-b", "feature"])
        try origin.write("f.txt", "feature\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "feature work"])
        let featureTip = try await origin.revParse("feature")
        try await origin.run(["checkout", "-q", "main"])

        try holder.write("refs/heads/feature", "ref: refs/heads/main\n", in: holder.root + "/.git")
        let (base, objects) = try await snapshot(of: origin, into: holder)
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "feature:refs/test/feature"], in: holder.root)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: base.sourceDeviceID, projectUUID: base.projectUUID,
            history: base.history, rootCheckout: base.rootCheckout,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/feature", tipSHA: featureTip)],
            headBranch: base.headBranch, headTipSHA: base.headTipSHA)

        await #expect(throws: HostGitSDKRefusal.linkBelowRoot) {
            _ = try await ProjectConvergenceFollower().follow(
                pin, objects: objects, repoPath: holder.root, followRoot: false)
        }
        #expect(try await holder.revParse("main") == mainBefore)
        #expect(holder.read("refs/heads/feature", in: holder.root + "/.git") == "ref: refs/heads/main\n")
    }

    /// Review sdk-3 F-3: a `refs/replace/<writer's tip>` planted in the holder names a commit whose tree says something
    /// else. The follower's `merge --ff-only` of the root's own branch now checks out the writer's real files
    /// (`GIT_NO_REPLACE_OBJECTS=1`, locked by the runner), and `status` agrees. Fails before: the work tree held the
    /// replacement's `README.md` while `status` showed nothing (E, 2.47.3).
    @Test("a replace ref planted in the holder never reaches the root checkout")
    func aReplaceRefNeverReachesTheRootCheckout() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let local = try await holder.revParse("main")

        try origin.write("README.md", "# landed on origin\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "origin edits README"])
        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let incoming = objects.branchTipSHA

        // The replacement: a commit on the holder's tip whose tree holds other text.
        try holder.write("README.md", "# planted replacement\n")
        try await holder.run(["add", "README.md"])
        let tree = try await holder.git.checked(["write-tree"], in: holder.root)
        let fake = try await holder.git.checked(["commit-tree", tree, "-p", local, "-m", "fake"], in: holder.root)
        try await holder.run(["reset", "-q", "--hard"])
        try await holder.git.checked(["update-ref", "refs/replace/\(incoming)", fake], in: holder.root)

        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: false)
        #expect(report.refs["refs/heads/main"] == .fastForwarded)
        #expect(try await holder.revParse("main") == incoming)
        #expect(holder.read("README.md") == "# landed on origin\n")
        #expect(try await holder.git.checked(["status", "--porcelain"], in: holder.root).isEmpty)
    }

}
