import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// Canary 1039 (atlas, 1037 -> 1039 at 15:38:50): a relaunched standby removed every lane an earlier
/// run left on its first pass, because the owner, which had set it aside while it was down, named
/// nobody for those sessions yet; a pass later the owner named it again and every lane restarted at
/// `reset:first-attach` (about 75 MB, the 288-session chat lane re-sent whole). Such a lane is now
/// retained, tree, state and record, until the owner names this host again (it resumes by cursor)
/// or its window runs out, or its session leaves the ledger (it goes as before, with the reason).
/// Built on the owner-and-standby mesh of `HydrangeaSharedWorktreeLaneTests` over a virtual clock.
@Suite(.serialized) struct HydrangeaLaneRelaunchRetentionTests {
    typealias Mesh = HydrangeaSharedWorktreeLaneTests.Mesh
    typealias Member = HydrangeaSharedWorktreeLaneTests.Member

    /// A Mac the owner may name instead of the standby while the standby is down.
    static let elsewhere = "mac-elsewhere"
    static let standbyMac = LaneTestMesh.standbyID

    static func lane(_ raw: String) -> LaneSubject { .session(sessionID: SessionID(rawValue: raw)) }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    static func stagedState(_ mesh: Mesh, _ raw: String) -> URL {
        HydrangeaLaneSessionDirectories(root: mesh.standbyRoot).state(named: raw)
    }

    /// The standby followed `lead` (staged at the final path when `staged`) to a complete
    /// replica, then stopped; relaunched, its owner names another Mac for now. Returns the
    /// relaunched mesh and the cursor the earlier run left.
    static func relaunchedWhileNamedElsewhere(
        staged: Bool
    ) async throws -> (mesh: Mesh, relaunched: Mesh, lead: Member, cursor: LaneCursor) {
        let mesh = try await Mesh.make(worktrees: ["group"], staging: staged)
        let lead = Member("lead", mesh.path("group"), created: 0)
        // Elected by the owner (staged), or named by this host's own "Standby Mac" (unstaged).
        mesh.publish([lead], elected: staged ? standbyMac : nil)
        await mesh.advance(1)
        await mesh.advance(1)
        let cursor = try #require(await mesh.standby.replica(lane("lead"))?.cursor)
        if staged {
            #expect(await mesh.standby.stagedTree(lead.id)?.standardizedFileURL.path
                == URL(fileURLWithPath: mesh.path("final")).standardizedFileURL.path)
        } else {
            #expect(mesh.laneDirectories() == ["lead"])
        }
        await mesh.standby.stop()

        let relaunched = await mesh.relaunchingStandby()
        relaunched.publish([lead], elected: elsewhere)
        await relaunched.advance(1)
        await relaunched.advance(1)
        return (mesh, relaunched, lead, cursor)
    }

    // MARK: - Re-elected: resumed by cursor

    @Test func aRelaunchedStagedStandbyResumesByCursorWithNoResetWhenElectedAgain() async throws {
        let (mesh, relaunched, lead, cursor) = try await Self.relaunchedWhileNamedElsewhere(staged: true)
        defer { mesh.cleanup() }
        let final = mesh.path("final")
        // Retained, not removed: its tree, state and record are where the earlier run left them.
        #expect(relaunched.standbyLog.all.contains(
            "lanes: retained session lead's staged lane from an earlier run, awaiting its owner"))
        #expect(!relaunched.standbyLog.all.contains { $0.hasPrefix("lanes: removed session lead's") })
        #expect(await relaunched.standby.replica(Self.lane("lead")) == nil)
        #expect(Self.exists(Self.stagedState(mesh, "lead").path))
        #expect(FileManager.default.contents(atPath: final + "/README.md") == Data("# group\n".utf8))
        let resets = await relaunched.resetFrames()
        let before = try #require(await relaunched.owner.servedStats(Self.lane("lead")))

        // The owner names this host again: the lane opens over what it holds and attaches with its
        // cursor; no reset frame travels.
        relaunched.publish([lead], elected: Self.standbyMac)
        await relaunched.advance(1)
        await relaunched.advance(1)
        let replica = try #require(await relaunched.standby.replica(Self.lane("lead")))
        #expect(replica.cursor?.epoch == cursor.epoch)
        #expect(replica.treeRoot.standardizedFileURL.path
            == URL(fileURLWithPath: final).standardizedFileURL.path)
        #expect(await relaunched.resetFrames() == resets)
        let after = try #require(await relaunched.owner.servedStats(Self.lane("lead")))
        #expect(after.resetsByRole[.standby, default: 0] == before.resetsByRole[.standby, default: 0])
        #expect(after.cursorResumes > before.cursorResumes)
        #expect(relaunched.standbyLog.starting("lanes: resumed session lead from the state an earlier run left")
            == ["lanes: resumed session lead from the state an earlier run left "
                + "(cursor \(cursor.epoch)/\(cursor.opSeq))"])
        #expect(FileManager.default.contents(atPath: final + "/README.md") == Data("# group\n".utf8))
    }

    // MARK: - Not re-elected: removed once the window is out

    // MARK: - The staged tree while retained

}
