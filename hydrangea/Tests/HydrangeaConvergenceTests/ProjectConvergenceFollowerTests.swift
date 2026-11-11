import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaConvergence

/// Live project convergence, phase 1: the follower's Git rules against real repositories.
///
/// The fixture stands in for what `applyFollowedPinObjects` leaves behind — the writer's objects
/// indexed into the holder, no ref moved, no file touched — by fetching a scratch ref that keeps
/// the writer's snapshot trees reachable. Everything after that is the production follower.
@Suite("Project convergence follower", .serialized)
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
        try await origin.run(["commit", "-m", "landed on origin"])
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
        try await origin.run(["commit", "-m", "origin side"])
        try holder.write("b.txt", "holder\n")
        try await holder.run(["add", "-A"])
        try await holder.run(["commit", "-m", "holder side"])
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

    @Test("leaves a branch checked out in a chat worktree alone and creates missing branches")
    func respectsChatWorktrees() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        try await origin.run(["checkout", "-q", "-b", "feature"])
        try origin.write("f.txt", "feature\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "-m", "feature work"])
        let featureTip = try await origin.revParse("feature")
        try await origin.run(["checkout", "-q", "main"])
        try origin.write("m.txt", "main\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "-m", "main work"])

        // The holder has its own chat sitting on `main` in a separate worktree, root detached.
        let chat = (holder.container as NSString).appendingPathComponent("chat")
        try await holder.run(["checkout", "-q", "--detach"])
        try await holder.run(["worktree", "add", "-q", chat, "main"])
        let chatTip = try await holder.revParse("main")

        let (base, objects) = try await snapshot(of: origin, into: holder)
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "feature:refs/test/feature"], in: holder.root)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: base.sourceDeviceID, projectUUID: base.projectUUID,
            history: base.history, rootCheckout: base.rootCheckout,
            branches: base.branches
                + [HydrangeaPinnedBranch(ref: "refs/heads/feature", tipSHA: featureTip)],
            headBranch: base.headBranch, headTipSHA: base.headTipSHA)
        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: false)

        guard case .checkedOutElsewhere? = report.refs["refs/heads/main"] else {
            Issue.record("expected main to be left to its chat, got \(String(describing: report.refs))")
            return
        }
        #expect(try await holder.revParse("main") == chatTip)
        #expect(report.refs["refs/heads/feature"] == .created)
        #expect(try await holder.revParse("feature") == featureTip)
        #expect(report.root == .notFollowed)
    }

    @Test("an integration waits only for writers it is strictly behind")
    func writersAheadIsStrictlyBehindOnly() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        let (same, _) = try await snapshot(of: origin, into: holder)
        let follower = ProjectConvergenceFollower()
        #expect(await follower.writersAhead(
            of: "refs/heads/main", pins: [same], repoPath: holder.root).isEmpty)

        // The writer moved on: the holder is strictly behind it.
        try origin.write("ahead.txt", "ahead\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "-m", "origin ahead"])
        // The new carrier is not a descendant of the old one; let the fetch recreate it.
        try await holder.run(["update-ref", "-d", "refs/test/carrier"])
        let (ahead, _) = try await snapshot(of: origin, into: holder)
        #expect(await follower.writersAhead(
            of: "refs/heads/main", pins: [ahead], repoPath: holder.root) == [writer])
        // A branch no writer's pin carries holds nothing up.
        #expect(await follower.writersAhead(
            of: "refs/heads/missing", pins: [ahead], repoPath: holder.root).isEmpty)

        // A divergence is not "behind": the follower parked it, and it predates the lease.
        try holder.write("holder.txt", "holder\n")
        try await holder.run(["add", "-A"])
        try await holder.run(["commit", "-m", "holder side"])
        #expect(await follower.writersAhead(
            of: "refs/heads/main", pins: [ahead], repoPath: holder.root).isEmpty)
    }

    @Test("a fast-forward a dirty root refuses is deferred, and lands once the root is clean")
    func dirtyRootDefersFastForwardUntilClean() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let holderTip = try await holder.revParse("main")

        try origin.write("README.md", "# landed on origin\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "-m", "origin edits README"])
        // The holder's own uncommitted edit to the same file: git will not fast-forward over it.
        try holder.write("README.md", "# holder's uncommitted edit\n")

        // A live root lane follows the root (no replay): only the branch is followed.
        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let deferred = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: false)
        #expect(deferred.refs["refs/heads/main"] == .deferredDirtyRoot)
        #expect(deferred.root == .notFollowed)
        #expect(try await holder.revParse("main") == holderTip)
        #expect(holder.read("README.md") == "# holder's uncommitted edit\n")

        // The root is clean again: the same pin, from the same objects, fast-forwards.
        try await holder.run(["checkout", "--", "README.md"])
        let landed = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder.root, followRoot: false)
        #expect(landed.refs["refs/heads/main"] == .fastForwarded)
        #expect(try await holder.revParse("main") == objects.branchTipSHA)
        #expect(holder.read("README.md") == "# landed on origin\n")
    }
}
