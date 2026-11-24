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

    @Test("leaves a branch checked out in a chat worktree alone and creates missing branches")
    func respectsChatWorktrees() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }

        try await origin.run(["checkout", "-q", "-b", "feature"])
        try origin.write("f.txt", "feature\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "feature work"])
        let featureTip = try await origin.revParse("feature")
        try await origin.run(["checkout", "-q", "main"])
        try origin.write("m.txt", "main\n")
        try await origin.run(["add", "-A"])
        try await origin.run(["commit", "--allow-empty", "-m", "main work"])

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
        try await origin.run(["commit", "--allow-empty", "-m", "origin ahead"])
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
        try await holder.run(["commit", "--allow-empty", "-m", "holder side"])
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
        try await origin.run(["commit", "--allow-empty", "-m", "origin edits README"])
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

    /// The Linux pass ("Linux node without a git identity"): with no identity anywhere (the builder's listing of the
    /// user's files on an empty global file and an empty folder as their home, the holder's own `user.*` removed), the
    /// follower's three bookkeeping commits (the backup, the replay's marker, the root lane's marker) succeed and carry
    /// `HostGitHardening.bookkeepingIdentity` as author and committer. Fails before: on a machine where git cannot guess
    /// an identity they failed ("Author identity unknown", h3-sdk-linux-1 L2); elsewhere they carried a guessed one.
    @Test("the follower's own commits carry the package's fixed identity")
    func bookkeepingCommitsCarryTheFixedIdentity() async throws {
        #if DEBUG
        let fixtures = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("hydrangea-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: fixtures + "/home", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: fixtures) }
        try "".write(toFile: fixtures + "/global", atomically: false, encoding: .utf8)
        let wanted = "Nucleic Hydrangea <hydrangea@nucleic.local>"
        try await HostGitSDKProfile.$testUserGlobalConfig.withValue(fixtures + "/global") {
            try await HostGitSDKProfile.$testConfigHome.withValue(fixtures + "/home") {
                let origin = try await GitTestRepo()
                defer { origin.cleanup() }
                let holder = try await holder(of: origin)
                defer { holder.cleanup() }
                for key in ["user.name", "user.email"] {
                    try await holder.git.checked(["config", "--unset", key], in: holder.root)
                }
                func identity(_ ref: String) async throws -> [String] {
                    let object = try await holder.git.checked(["cat-file", "-p", ref], in: holder.root)
                    return object.split(separator: "\n").map(String.init)
                        .filter { $0.hasPrefix("author ") || $0.hasPrefix("committer ") }
                }
                func carriesFixedIdentity(_ lines: [String]) -> Bool {
                    lines.count == 2 && lines.allSatisfy { $0.contains(" " + wanted + " ") }
                }

                try origin.write("README.md", "# origin's version\n")
                try holder.write("README.md", "# holder's version\n")
                let (pin, objects) = try await snapshot(of: origin, into: holder)
                let follower = ProjectConvergenceFollower()
                let report = try await follower.follow(pin, objects: objects, repoPath: holder.root, followRoot: true)
                guard case .replayed(let backupRef?) = report.root else {
                    Issue.record("expected a backed-up replay, got \(report.root)")
                    return
                }
                let marker = ProjectConvergenceFollower.appliedRefPrefix + ProjectConvergenceFollower.refComponent(writer)
                #expect(carriesFixedIdentity(try await identity(backupRef)), "the backup")
                #expect(carriesFixedIdentity(try await identity(marker)), "the replay's marker")
                let moved = try await follower.recordLaneApplied(
                    writer: writer, repoPath: holder.root,
                    floor: ProjectConvergenceFollower.LaneFloor(generation: 9, seq: 9))
                #expect(moved)
                #expect(carriesFixedIdentity(try await identity(marker)), "the root lane's marker")
            }
        }
        #endif
    }

    /// h3-sdk-int-4 (assigned correction two; renamed h3-sdk-fix-7, class T): a read that runs WITHOUT the profile and
    /// never answers (a config file swapped for a FIFO, say) is bounded by the runner's cap for reads without the profile
    /// (`HostGitHardening.unprofiledReadTimeout`, 30 s, was the runner's 600 s), and killed at the cap it is
    /// `HostGitSDKRefusal.readTimedOut`: `follow` throws `.readTimedOut`, nothing moves. The stand-in git answers
    /// `version` and never answers `worktree` or `rev-parse` (the follower's first call is `worktree list`). Fails
    /// without the change: the call waited 600 s and threw `GitError.timedOut`.
    @Test("an un-profiled read that never answers ends the follow with the read time-out refusal within its bound")
    func anUnprofiledReadThatNeverAnswersIsRefusedWithinItsBound() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let (pin, objects) = try await snapshot(of: origin, into: holder)
        let mainBefore = try await holder.revParse("main")

        let bin = (NSTemporaryDirectory() as NSString).appendingPathComponent("hydrangea-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: bin) }
        let standIn = bin + "/git"
        let script = """
            #!/bin/sh
            if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
            for argument in "$@"; do
              case "$argument" in worktree|rev-parse) exec sleep 120 ;; esac
            done
            exit 1

            """
        try script.write(toFile: standIn, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)

        let bound = HostGitHardening.unprofiledReadTimeout
        let started = ContinuousClock.now
        await #expect(throws: HostGitSDKRefusal.readTimedOut) {
            _ = try await ProjectConvergenceFollower(git: GitRunner(executable: standIn)).follow(
                pin, objects: objects, repoPath: holder.root, followRoot: true)
        }
        let elapsed = ContinuousClock.now - started
        #expect(bound == 30)
        #expect(elapsed >= .seconds(bound - 1), "returned after \(elapsed): the read was not waited for")
        #expect(elapsed < .seconds(bound + 20), "returned after \(elapsed), the bound is \(bound) s")
        #expect(try await holder.revParse("main") == mainBefore)
    }
}
