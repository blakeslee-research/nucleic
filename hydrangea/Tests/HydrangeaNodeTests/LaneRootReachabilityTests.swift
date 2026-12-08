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

    // MARK: - The node: a mirror's removal under a linked `.lanes`

    // MARK: - h3-sdk-fix-5-q1: the seed and the promotion (review sdk-2, B-2, B-4, S4)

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

}
