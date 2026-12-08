import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5 wave 4 (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §7): the live transcript tap,
/// the head-advanced trigger on the follow loop, lanes placed beside the host's worktrees, and
/// the native cut a Codex checkpoint carries.
@Suite(.serialized) struct HydrangeaNodeLanesWave4Tests {
    typealias Mesh = LaneTestMesh

    // MARK: - The live transcript tap (§3.5)

    // MARK: - Lanes beside the worktrees (§3.4)

    // MARK: - A Codex checkpoint's native cut

    // MARK: - The head-advanced trigger (§3.1)

    private actor PinReads {
        var namespaces: [UUID] = []
        func read(_ namespace: UUID) { namespaces.append(namespace) }
    }

    @Test func aPushedProjectHeadFollowsItsProjectAtOnce() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let own = UUID()
        let origin = UUID()
        let reads = PinReads()
        let delegate = ScriptedConvergenceDelegate(
            candidates: [],
            projects: [HydrangeaConvergenceProject(
                projectID: "p", name: "Project", projectUUID: own, rootPath: "/nonexistent",
                sourceNamespaces: [origin], rootSourceDeviceID: "origin-mac")])
        let convergence = HydrangeaNodeConvergence(environment: HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock, delegate: delegate, fence: HydrangeaProjectMutationFence(),
            followablePins: { namespace in
                await reads.read(namespace)
                return .success([])
            },
            applyFollowedPinObjects: { _, _ in nil }, captureTargets: { [] },
            capture: { _ in false }, localDeviceID: { "host" }, standbyDeviceID: { nil },
            connectedPeerIDs: { [] }, coverageChanged: {}, log: { _ in }))
        await convergence.start()
        // The loop's first pass (no virtual time passes after it, so no second one).
        for _ in 0..<200 where await reads.namespaces.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await reads.namespaces.count == 2)

        func head(_ namespace: UUID, _ stream: HydrangeaStreamKind, session: String? = nil)
            -> HydrangeaHead
        {
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: namespace, stream: stream, sessionID: session),
                manifestID: "m", ownerGeneration: 1, snapshotSeq: 1)
        }
        // Ignored: a session's head, a native transcript, a namespace no checkout reads.
        convergence.noteHeadAdvanced(head(origin, .worktreeSnapshot, session: "s"), from: "origin-mac")
        convergence.noteHeadAdvanced(head(origin, .nativeTranscript), from: "origin-mac")
        convergence.noteHeadAdvanced(head(UUID(), .history), from: "origin-mac")
        // Followed at once: the origin's history head.
        convergence.noteHeadAdvanced(head(origin, .history), from: "origin-mac")
        for _ in 0..<200 where await reads.namespaces.count < 4 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await reads.namespaces == [own, origin, own, origin])
        #expect(await convergence.headTriggeredFollows == 1)
        await convergence.stop()
    }
}
