import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@testable import HydrangeaConvergence

/// h3-sdk-fix-9 (S8-1, class P): the follower reads its applied marker's message with a 64 KiB output limit
/// (`ProjectConvergenceFollower.laneFloor`), so a marker commit planted with a huge message is refused, never read
/// whole, and the refusal fails the call instead of reading as "no floor". Real git, through the production runner, in
/// throwaway repositories (`GitTestRepo`); the planted message is 128 KiB, never more.
@Suite("Project convergence follower: round nine, the marker's output limit", .serialized, .localGitTransport)
struct ProjectConvergenceFollowerRoundNineTests {
    private let writer = "origin-device"

    /// A marker commit with HEAD's tree and a 128 KiB message is planted at `refs/nucleic/convergence/applied/<writer>`;
    /// `recordLaneApplied` with the work tree unchanged would find the marker's tree equal to its own and read the
    /// marker's floor: the call is refused instead. h3-sdk-fix-10 (owner's answer Q-D, 2026-11-26): the marker size
    /// guard (`refuseHugeMarker`, `cat-file -s`) now refuses first, with `.repositoryStateTooLarge` (it was
    /// `.readOutputTooLarge`, from the `outputLimit: 64 << 10` of `laneFloor`'s `log -1 --format=%B`, which is now the
    /// second line of defence). An honest marker (the follower's own message with a floor) is then read as before: the
    /// same call with the same floor moves nothing. Both platforms.
    @Test(.timeLimit(.minutes(2))) func aPlantedHugeMarkerMessageIsRefusedNotReadAsNoFloor() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        let line = String(String(repeating: "0123456789abcdef", count: 4).dropLast())
        let planted = (repo.container as NSString).appendingPathComponent("planted-message")
        try String(repeating: line + "\n", count: 2048).write(toFile: planted, atomically: true, encoding: .utf8)
        let huge = try await repo.git.checked(["commit-tree", tree, "-p", head, "-F", planted], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, huge], in: repo.root)
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        #expect(try await repo.revParse(markerRef) == huge, "the refused call moved the marker")

        let honest = try await repo.git.checked(
            ["commit-tree", tree, "-p", head, "-m", "Nucleic convergence marker\n\nlane-floor=1.5"], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, honest], in: repo.root)
        let moved = try await follower.recordLaneApplied(
            writer: writer, repoPath: repo.root, floor: .init(generation: 1, seq: 5))
        #expect(moved == false)
        #expect(try await repo.revParse(markerRef) == honest)
    }
}
