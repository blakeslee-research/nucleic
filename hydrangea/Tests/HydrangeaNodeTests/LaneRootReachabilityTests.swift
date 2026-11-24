import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaConvergence

@testable import HydrangeaNode

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// h3-sdk-fix-4-p1 (lane review 2, S1-A): the node's own operations on a lane's FOLDER (attach, removal, move, set
/// aside, the seed's listing) reach it by the replica's own walk (`LaneFolder`: the anchor opened by its path, every
/// folder below it opened without following a link). A lane folder reached through a link is left alone and reported;
/// nothing is ever removed, moved or replaced through the link.
///
/// The review's chain: a link at the lanes folder (`<checkout>/.nucleic/worktrees/.lanes -> <victim>`) where the victim
/// holds a directory named like a peer's session (`Documents`). Before this round: the attach removed
/// `<victim>/Documents/.git` and registered the folder, and the unfollow ran `git worktree remove --force` and
/// `removeItem` on it, deleting the victim's folder.
@Suite("Lane folders reached without passing a link (H3)", .serialized, .localGitTransport)
struct LaneRootReachabilityTests {
    typealias Placement = HydrangeaLaneMirrorPlacementTests
    typealias Member = HydrangeaLaneMirrorTests.Member

    /// A checkout with one commit, and a victim folder holding `Documents/keep.txt` and a repository of its own
    /// (`Documents/.git/HEAD`); `<checkout>/.nucleic/worktrees/.lanes` is a link to the victim.
    struct Layout {
        let root: URL
        let checkout: URL
        let victim: URL
        let lane: URL
        let base: String

        init() throws {
            let fm = FileManager.default
            root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("lane-reach-\(UUID().uuidString)")
            checkout = root.appendingPathComponent("checkout")
            victim = root.appendingPathComponent("victim")
            try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: victim.appendingPathComponent("Documents/.git"), withIntermediateDirectories: true)
            try Data("keep\n".utf8).write(to: victim.appendingPathComponent("Documents/keep.txt"))
            try Data("ref: refs/heads/main\n".utf8)
                .write(to: victim.appendingPathComponent("Documents/.git/HEAD"))
            try Self.git(["init", "-q", "-b", "main"], in: checkout.path)
            try Self.git(
                ["-c", "user.name=lane-test", "-c", "user.email=lane-test@example.invalid",
                 "commit", "-q", "--allow-empty", "-m", "base"],
                in: checkout.path)
            base = try Self.gitOutput(["rev-parse", "HEAD"], in: checkout.path)
            try fm.createDirectory(
                at: checkout.appendingPathComponent(".nucleic/worktrees"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(
                at: checkout.appendingPathComponent(".nucleic/worktrees/.lanes"), withDestinationURL: victim)
            lane = checkout.appendingPathComponent(".nucleic/worktrees/.lanes/Documents")
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        /// The victim as it was made: its folder, its file and its repository's `HEAD`, untouched.
        func victimIntact() -> Bool {
            let fm = FileManager.default
            var directory: ObjCBool = false
            return fm.contents(atPath: victim.appendingPathComponent("Documents/keep.txt").path) == Data("keep\n".utf8)
                && fm.fileExists(atPath: victim.appendingPathComponent("Documents/.git").path, isDirectory: &directory)
                && directory.boolValue
                && fm.contents(atPath: victim.appendingPathComponent("Documents/.git/HEAD").path) != nil
        }

        static func git(_ args: [String], in directory: String) throws {
            _ = try gitOutput(args, in: directory)
        }

        static func gitOutput(_ args: [String], in directory: String) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git"] + args
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            process.environment = environment
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw CocoaError(.executableLoad)
            }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: - The folder, as the node reaches it

    /// The predicate every node site asks first (the seed in `open`, the attach pass, removal, set-aside, promotion):
    /// a lane folder below a linked `.lanes` is refused with the readable reason, by the SAME walk the replica uses
    /// (the replica opened over that folder reports the same refusal). Fails before this round: `LaneFolder` and
    /// `LaneReplica.folder` did not exist (the node had no such check).
    @Test func aLaneFolderBelowALinkedLanesFolderIsRefusedByTheReplicasOwnWalk() throws {
        let layout = try Layout()
        defer { layout.cleanup() }
        let node = layout.root.appendingPathComponent("node")
        let folder = LaneFolder(root: layout.lane, checkout: layout.checkout.path, nodeRoot: node)
        let refusal = try #require(folder.refusal)
        #expect(refusal == "the lane's folder is reached through a link: .nucleic/worktrees/.lanes")

        let replica = LaneReplica(
            subject: lane("Documents"), treeRoot: layout.lane,
            anchor: LaneReplica.anchor(for: layout.lane, checkout: layout.checkout.path, nodeRoot: node),
            stateRoot: layout.root.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: layout.root.appendingPathComponent("chunks")))
        #expect(replica.folder.refusal == refusal)
        #expect(layout.victimIntact())
    }

    /// The unfollow's removal (`LaneWorktree.remove`, public form and the node's folder form): the victim folder
    /// survives, and the reason comes back for the node to report. Fails before this round: `removeItem(at: lane)`
    /// deleted `<victim>/Documents` through the link.
    @Test func removingALaneReachedThroughALinkRemovesNothing() async throws {
        let layout = try Layout()
        defer { layout.cleanup() }
        let worktrees = LaneWorktree()

        await worktrees.remove(layout.lane, repo: layout.checkout.path)
        #expect(layout.victimIntact())

        let folder = LaneFolder(
            root: layout.lane, checkout: layout.checkout.path, nodeRoot: layout.root.appendingPathComponent("node"))
        let refusal = await worktrees.remove(folder, repo: layout.checkout.path)
        #expect(refusal?.contains("reached through a link") == true)
        #expect(layout.victimIntact())
    }

    /// The attach: nothing in the victim folder is removed or replaced (its `.git` stays the victim's repository), and
    /// no worktree is registered at the path. Fails before this round: the attach removed `<victim>/Documents/.git`
    /// and moved a gitfile in.
    @Test func attachingALaneReachedThroughALinkTouchesNothing() async throws {
        let layout = try Layout()
        defer { layout.cleanup() }

        let made = await LaneWorktree().attach(
            layout.lane, repo: layout.checkout.path, base: layout.base, name: "Documents")

        #expect(!made)
        #expect(layout.victimIntact())
        let list = try Layout.gitOutput(["worktree", "list", "--porcelain"], in: layout.checkout.path)
        #expect(!list.contains("Documents"))
        #expect(!FileManager.default.fileExists(atPath: layout.victim.appendingPathComponent(".lane-attach").path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: layout.victim.path)) ?? []
        #expect(leftovers == ["Documents"])
    }

    /// The move (a rekey's, a mirror's placement, a staged tree set aside): the victim folder is not moved away.
    /// Fails before this round: `rename(2)` by path moved `<victim>/Documents` to the destination.
    @Test func movingALaneReachedThroughALinkMovesNothing() throws {
        let layout = try Layout()
        defer { layout.cleanup() }
        let destination = layout.root.appendingPathComponent("aside/Documents")

        #expect(throws: (any Error).self) { try LaneWorktree().move(layout.lane, to: destination) }

        #expect(layout.victimIntact())
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    /// The crash-left moving lock is cleared through the folder's own walk only: a folder reached through a link is
    /// left alone (false), its `.git` never read by path. Fails before this round: `clearMovingLock` read
    /// `<victim>/Documents/.git` by path (here a directory: nothing to clear either way, so this pins the refusal).
    @Test func theMovingLockOfALaneReachedThroughALinkIsLeftAlone() throws {
        let layout = try Layout()
        defer { layout.cleanup() }
        let folder = LaneFolder(
            root: layout.lane, checkout: layout.checkout.path, nodeRoot: layout.root.appendingPathComponent("node"))
        #expect(!LaneWorktree.clearMovingLock(folder))
        #expect(layout.victimIntact())
    }

    /// The folder operations on an honest lane: made, its `.git` file replaced as an object, moved by `renameat`,
    /// removed through descriptors; a link AT the folder's own name is unlinked as itself, its target untouched.
    /// Pins the honest behaviour of the new descriptor operations.
    @Test func honestFolderOperationsWorkAndALinkAtTheNameIsRemovedAsItself() throws {
        let layout = try Layout()
        defer { layout.cleanup() }
        let fm = FileManager.default
        let node = layout.root.appendingPathComponent("node")
        // An honest base beside the linked one: `<checkout>/.nucleic/worktrees/honest/<id>`.
        let honest = layout.checkout.appendingPathComponent(".nucleic/worktrees/honest/s1")
        let folder = LaneFolder(root: honest, checkout: layout.checkout.path, nodeRoot: node)
        #expect(folder.refusal == nil)
        try folder.create()
        #expect(try folder.kind() == .directory)
        try Data("x\n".utf8).write(to: honest.appendingPathComponent("x.txt"))
        let target = try #require(folder.sibling("s2"))
        try folder.move(to: target)
        #expect(!fm.fileExists(atPath: honest.path))
        #expect(fm.contents(atPath: target.root.appendingPathComponent("x.txt").path) == Data("x\n".utf8))
        try target.remove()
        #expect(!fm.fileExists(atPath: target.root.path))

        // A link at the folder's own name: removed as a link; what it points at stays.
        try fm.createSymbolicLink(at: honest, withDestinationURL: layout.victim.appendingPathComponent("Documents"))
        try folder.remove()
        #expect((try? fm.destinationOfSymbolicLink(atPath: honest.path)) == nil)
        #expect(layout.victimIntact())
    }

    // MARK: - The node: a mirror's removal under a linked `.lanes`

    /// The node end to end (the third Mac of the mirror rig): a mirror placed under `<base>/.lanes/` (its final path
    /// taken), then `.lanes` swapped for a link to a victim folder holding the same session's directory (the real
    /// mirror tree, moved there), then the mirror ends. The removal is put off and the folder reported with the
    /// blocked applies; the victim's directory survives. Fails before this round: `git worktree remove --force` of the
    /// path resolved through the link and deleted `<victim>/alpha-lead`.
    @Test func aMirrorsRemovalThroughALinkedLanesFolderLeavesTheVictimAlone() async throws {
        let mesh = try await Placement.make()
        defer { mesh.cleanup() }
        let fm = FileManager.default
        let taken = mesh.path("mirror-base/alpha-lead")
        try fm.createDirectory(atPath: mesh.path("mirror-base"), withIntermediateDirectories: true)
        _ = try await GitRunner().checked(
            ["worktree", "add", "-q", "-b", "nucleic/mine", taken, "HEAD"], in: mesh.mirrorRepo)
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await Placement.advance(mesh, times: 3)
        let mirror = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(mirror.path == mesh.path("mirror-base/.lanes/alpha-lead"))
        #expect(await HydrangeaLaneMirrorTests.untilAttached(mirror))

        let lanes = mesh.path("mirror-base/.lanes")
        let victim = mesh.path("victim")
        try fm.moveItem(atPath: lanes, toPath: victim)
        try fm.createSymbolicLink(atPath: lanes, withDestinationPath: victim)
        let victimTree = (victim as NSString).appendingPathComponent("alpha-lead")
        let before = LaneTestMesh.files(under: victimTree)
        #expect(!before.isEmpty)

        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        await Placement.advance(mesh, times: 2)

        #expect(Placement.exists(victimTree))
        #expect(LaneTestMesh.files(under: victimTree) == before)
        let blocks = await mesh.mirror.laneApplyBlocks()
        #expect(blocks.contains { $0.path == mirror.path && $0.reason.contains("reached through a link") })
    }

    // MARK: - h3-sdk-fix-5-q1: the seed and the promotion (review sdk-2, B-2, B-4, S4)

    /// The node's seed of a lane folder (`HydrangeaNodeLanes.seedThroughFolder`: what `open`, a lease's re-pointed
    /// listing and a tombstoned mirror's adoption call) reads only the lane's own folder. Honest: the lane's file is
    /// seeded. The lanes folder swapped for a link to a victim WHILE the folder is listed (the listing is git's, by
    /// path): the seed is discarded. And a read after such a swap, through the folder's files, takes nothing of the
    /// victim. Protects `folder.files` (the walk's reads), the identity compared around the listing, and the three node
    /// sites that call it. Fails on the code before this round: the seed listed and read BY PATH after the check (no
    /// `seedThroughFolder`, `LaneFolder.files` or `LaneFolder.identity` existed), so the victim's `secret.txt` was
    /// read and hashed into the baseline. `open` itself has no seam between its check and git's listing; this drives
    /// the function it calls, with the listing as the seam.
    @Test func theSeedReadsOnlyTheLanesOwnFolderAndDropsOneSwappedWhileListed() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-seed-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let checkout = root.appendingPathComponent("checkout")
        let lanes = checkout.appendingPathComponent(".nucleic/worktrees/.lanes")
        let aside = checkout.appendingPathComponent(".nucleic/worktrees/aside")
        let lane = lanes.appendingPathComponent("s")
        let victim = root.appendingPathComponent("victim")
        try fm.createDirectory(at: lane, withIntermediateDirectories: true)
        try fm.createDirectory(at: victim.appendingPathComponent("s"), withIntermediateDirectories: true)
        try Data("own\n".utf8).write(to: lane.appendingPathComponent("own.txt"))
        try Data("victim\n".utf8).write(to: victim.appendingPathComponent("s/secret.txt"))
        let folder = LaneFolder(root: lane, checkout: checkout.path, nodeRoot: root.appendingPathComponent("node"))
        #expect(folder.refusal == nil)

        let honest = try #require(await HydrangeaNodeLanes.seedThroughFolder(folder, key: LaneTestMesh.key) { _ in
            LaneListing(paths: ["own.txt"], base: nil, scope: nil, completeness: .notRepository)
        })
        #expect(honest.outcome == .seeded(partial: []))
        #expect(honest.capturer.entries["own.txt"]?.digest == HydrangeaLaneKey.digest(Data("own\n".utf8)))

        let swapped = await HydrangeaNodeLanes.seedThroughFolder(folder, key: LaneTestMesh.key) { _ in
            let fm = FileManager.default
            try? fm.moveItem(at: lanes, to: aside)
            try? fm.createSymbolicLink(at: lanes, withDestinationURL: victim)
            return LaneListing(paths: ["own.txt", "secret.txt"], base: nil, scope: nil, completeness: .notRepository)
        }
        #expect(swapped == nil)
        #expect((try? fm.destinationOfSymbolicLink(atPath: lanes.path)) != nil, "the swap happened")

        // The reads themselves, after the swap: nothing of the victim is read through the folder's files.
        var capturer = LaneCapturer(root: lane.path, key: LaneTestMesh.key, fileSystem: folder.files)
        _ = capturer.seed(LaneListing(paths: ["secret.txt"], base: nil, scope: nil, completeness: .notRepository))
        #expect(capturer.entries["secret.txt"]?.digest != HydrangeaLaneKey.digest(Data("victim\n".utf8)))
        #expect(fm.contents(atPath: victim.appendingPathComponent("s/secret.txt").path) == Data("victim\n".utf8))
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-6): the review's put-back swap. While git lists, the lanes folder is moved
    /// aside, a link to a victim put in its place (git would list the victim's `s`: `own.txt` with other bytes and
    /// `secret.txt`), then the original put back before the seed looks again. Not detectable afterwards (the path names
    /// the held folder again), and HARMLESS now: the seed reads only the folder it held from before the listing
    /// (`LaneFolder.heldTree()`), so `own.txt` is the lane's own bytes and `secret.txt`, which the held folder lacks,
    /// reads as absent; nothing of the victim enters the baseline, which can only be smaller than the folder (names git
    /// did not list there). A swap LEFT in place is discarded (the test above). Protects the held root in
    /// `HydrangeaNodeLanes.seedThroughFolder`. Passes on the code before this round too, by reading (its reads came
    /// after the put-back, by a walk that reached the restored folder): it pins the outcome the round keeps; the swap
    /// DURING the reads, which the old code read from the other folder, is tested in HydrangeaConvergenceTests
    /// (`aHeldTreeReadsTheFolderItHoldsWhateverItsPathNamesLater`).
    ///
    /// h3-sdk-int-4 (proof v, the supervisor's Q1): a PIN, not a proof. It also passes with the held tree's reads
    /// switched back to reads by path (the swap and the put-back both happen inside the listing, before any read); the
    /// proof of the held root is the containment test named above, which fails so.
    @Test func aSwapPutBackWhileTheFolderIsListedLeavesOnlyTheHeldFoldersContent() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-seed-putback-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let checkout = root.appendingPathComponent("checkout")
        let lanes = checkout.appendingPathComponent(".nucleic/worktrees/.lanes")
        let aside = checkout.appendingPathComponent(".nucleic/worktrees/aside")
        let lane = lanes.appendingPathComponent("s")
        let victim = root.appendingPathComponent("victim")
        try fm.createDirectory(at: lane, withIntermediateDirectories: true)
        try fm.createDirectory(at: victim.appendingPathComponent("s"), withIntermediateDirectories: true)
        try Data("own\n".utf8).write(to: lane.appendingPathComponent("own.txt"))
        try Data("victim own\n".utf8).write(to: victim.appendingPathComponent("s/own.txt"))
        try Data("victim\n".utf8).write(to: victim.appendingPathComponent("s/secret.txt"))
        let folder = LaneFolder(root: lane, checkout: checkout.path, nodeRoot: root.appendingPathComponent("node"))

        let seeded = try #require(await HydrangeaNodeLanes.seedThroughFolder(folder, key: LaneTestMesh.key) { _ in
            let fm = FileManager.default
            try? fm.moveItem(at: lanes, to: aside)
            try? fm.createSymbolicLink(at: lanes, withDestinationURL: victim)
            // Here git would list the victim's `s`.
            try? fm.removeItem(at: lanes)
            try? fm.moveItem(at: aside, to: lanes)
            return LaneListing(paths: ["own.txt", "secret.txt"], base: nil, scope: nil, completeness: .notRepository)
        })
        #expect(seeded.outcome == .seeded(partial: []))
        #expect(seeded.capturer.entries["own.txt"]?.digest == HydrangeaLaneKey.digest(Data("own\n".utf8)))
        #expect(seeded.capturer.entries["secret.txt"] == nil)
        #expect(seeded.capturer.entries.count == 1)
        #expect(fm.contents(atPath: victim.appendingPathComponent("s/secret.txt").path) == Data("victim\n".utf8))
    }

    /// A promotion of a lane whose folder is reached through a link (the lane's own folder swapped for one): refused
    /// with the reason, nothing adopted, the link's target untouched, and the folder listed with the blocked applies.
    /// Once the link is gone the promotion goes through and its record goes with it. Protects the folder check in
    /// `HydrangeaNodeLanes.promote` at node level (review sdk-2 S4: only the folder-level tests did) and the record's
    /// clearing (`clearFolderLeftAlone(_:doing:)`, B-4). The clearing fails on the code before this round (the record
    /// stayed listed for ever after the promotion went through); the refusal itself passed before (pins it).
    @Test func aPromotionThroughALinkIsRefusedReportedAndClearedOnceItGoesThrough() async throws {
        let mesh = try await LaneTestMesh.make(committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        let lane = try #require(await mesh.standby.replica(LaneTestMesh.subject)).treeRoot
        let fm = FileManager.default
        let victim = URL(fileURLWithPath: mesh.container).appendingPathComponent("victim-tree")
        try fm.moveItem(at: lane, to: victim)
        try fm.createSymbolicLink(at: lane, withDestinationURL: victim)
        let before = LaneTestMesh.files(under: victim.path)
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        func promote() async -> Result<HydrangeaLanePromotion, HydrangeaNodeLanes.PromotionRefusal> {
            await mesh.standby.promote(
                LaneTestMesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
                branch: "nucleic/lane-chat", rollBackToCheckpoint: false, nativePlacement: nil)
        }
        func promotionRecorded() async -> Bool {
            await mesh.standby.laneApplyBlocks().contains {
                $0.path == lane.path && $0.reason.hasPrefix("the promotion left alone")
            }
        }

        let refused = await promote()
        guard case .failure(.adoption(.git(let text))) = refused else {
            Issue.record("not refused for the link: \(refused)")
            return
        }
        #expect(text.contains("reached through a link"))
        #expect(!fm.fileExists(atPath: destination.path))
        #expect(LaneTestMesh.files(under: victim.path) == before)
        #expect(await promotionRecorded())

        try fm.removeItem(at: lane)
        try fm.moveItem(at: victim, to: lane)
        let promoted = await promote()
        guard case .success = promoted else {
            Issue.record("not promoted once the link was gone: \(promoted)")
            return
        }
        #expect(!(await promotionRecorded()))
        await mesh.standby.finishPromotion(LaneTestMesh.session, committed: true)
    }

    // MARK: - The transfer importer's component test, on bytes (point 7)

    /// h3-sdk-fix-4-p1: `SessionTransferImporter.isSafePathComponent` decides on bytes. Ordinary names answer as
    /// before; a `/` merged with a mark (`l/\u{301}x`) or after a Prepend code point, NUL, `..`, a leading `.` or `-`,
    /// non-ASCII and over 255 bytes are refused. (The ASCII allow-list refused the merged forms before this round too:
    /// this pins that the byte rewrite kept every answer.) There is no `isStagingPathComponent` in this file; that
    /// test is the app's (`AppStore+ProjectConvergence.swift`), another worker's.
    @Test func theImportersComponentTestIsOnBytes() {
        for name in ["abc", "A-1_b.c", "nucleic-s1", String(repeating: "a", count: 255), "x.y"] {
            #expect(SessionTransferImporter.isSafePathComponent(name), "\(name)")
        }
        for name in ["", ".", "..", ".hidden", "-opt", "a..b", "a/b", "l/\u{301}x", "l\u{600}/x", "a\u{0}b",
                     "caf\u{E9}", "a\\b", String(repeating: "a", count: 256), "\u{301}x"] {
            #expect(!SessionTransferImporter.isSafePathComponent(name), "\(name.debugDescription)")
        }
    }
}
