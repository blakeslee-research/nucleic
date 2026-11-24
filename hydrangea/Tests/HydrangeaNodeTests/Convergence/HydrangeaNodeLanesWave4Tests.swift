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

    @Test func theTapWatchesOnlyStreamedSessionsAndPumpsWithoutTheTick() async throws {
        let tap = HydrangeaLaneTranscriptTap()
        let mesh = try await Mesh.make(transcriptTap: tap)
        defer { mesh.cleanup() }

        // Nobody streams the session yet: a note costs a lookup and leaves nothing pending.
        tap.note(Mesh.session)
        #expect(tap.take().isEmpty)

        await mesh.mirror.writeFull([], epoch: 0)
        await mesh.advance(0)
        #expect(tap.watchedSessions == [Mesh.session])
        tap.note(SessionID(rawValue: "someone-else"))
        #expect(tap.take().isEmpty)

        // An append goes out on the tap's pump, with no virtual time passing (not the 1 s tick).
        await mesh.transcript.append(3)
        tap.note(Mesh.session)
        await mesh.owner.pumpTapped()
        await mesh.settle()
        #expect(await mesh.mirror.held?.seq == 3)
        #expect(await mesh.owner.stats.tappedPumps == 1)

        // Once the standby leaves, the session is no longer watched.
        await mesh.owner.serve(
            LaneFollowRequest(subject: Mesh.subject, role: .standby, stop: true),
            from: SyncLanePeer(deviceID: Mesh.standbyID, grantedScope: .control),
            sink: { _ in true })
        #expect(tap.watchedSessions.isEmpty)
    }

    @Test func aTappedAppendReachesTheStandbyWithinOneWindow() async throws {
        let tap = HydrangeaLaneTranscriptTap()
        let mesh = try await Mesh.make(transcriptTap: tap)
        defer { mesh.cleanup() }
        await mesh.mirror.writeFull([], epoch: 0)
        await mesh.advance(0)
        await mesh.owner.start()
        await mesh.settle()
        let before = await mesh.mirror.held?.seq ?? 0

        await mesh.transcript.append(2)
        tap.note(Mesh.session)
        tap.note(Mesh.session)   // the same window: one pump
        // Let the window's sleeper register, then close the window on the virtual clock.
        for _ in 0..<100 where mesh.clock.pendingSleepers < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        mesh.clock.advance(by: HydrangeaLaneTranscriptTap.window)
        for _ in 0..<200 where (await mesh.mirror.held?.seq ?? 0) < before + 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await mesh.mirror.held?.seq == before + 2)
        #expect(await mesh.owner.stats.tappedPumps == 1)
        await mesh.owner.stop()
    }

    // MARK: - Lanes beside the worktrees (§3.4)

    @Test func aLaneIsPlacedWhereTheHostSaysAndAnOldDefaultLaneIsRebuiltThere() async throws {
        let mesh = try await Mesh.make(committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        // A lane an earlier run kept under the node's default directory.
        let stale = URL(fileURLWithPath: mesh.container)
            .appendingPathComponent("standby-convergence/lanes/lane-chat/tree")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("stale\n".utf8).write(to: stale.appendingPathComponent("old.txt"))

        let base = (repo as NSString).appendingPathComponent(".nucleic/worktrees")
        let placed = HydrangeaLanePlacement.path(worktreeBase: base, session: Mesh.session)
        #expect(placed == base + "/.lanes/lane-chat")
        mesh.standbyDelegate.setLanePath(placed)
        await mesh.advance(0)
        await mesh.advance(1)

        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(replica.treeRoot.path == placed)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(await mesh.standby.stats.relocatedLanes == 1)
        #expect(await mesh.standbyMatchesOwner())
        // h3-sdk-fix-8 (N1, harness wait, no expectation changed): the attach may land after the frames stop moving.
        await mesh.settle(until: { LaneWorktree.isAttached(replica.treeRoot) })
        #expect(LaneWorktree.isAttached(replica.treeRoot))
        // The lane's state stays under the durability root, never beside the worktrees.
        #expect(!FileManager.default.fileExists(atPath: placed + "/lane.json"))
    }

    @Test func aHexEncodedSessionStaysOneDirectory() {
        let odd = SessionID(rawValue: "a/b c")
        let path = HydrangeaLanePlacement.path(worktreeBase: "/w", session: odd)
        #expect(path == "/w/.lanes/x612f622063")
        #expect(HydrangeaNodeLanes.directoryName(odd.rawValue) == "x612f622063")
    }

    // MARK: - A Codex checkpoint's native cut

    @Test func aCodexCheckpointWaitsForItsRolloutBytes() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let rollout = URL(fileURLWithPath: mesh.container).appendingPathComponent("rollout.jsonl")
        let native = Data("{\"a\":1}\n{\"b\":2}\n".utf8)
        try native.write(to: rollout)
        await mesh.advance(0)
        let checkpoint = HydrangeaDrillPromotionFromLaneTests.codexCheckpoint(
            step: 1, native: native)
        let accepted = LaneAcceptedCheckpoint(laneOpSeq: 0, stepIndex: 1, checkpoint: checkpoint)
        let boundary = try #require(accepted.nativeBoundary)
        #expect(boundary.byteLength == UInt64(native.count))
        #expect(boundary.sha256 == HydrangeaLaneKey.digest(native))
        #expect(boundary.relativePath == HydrangeaDrillPromotionFromLaneTests.relativeNative)

        // Without the rollout on the stream the fence is held; once it streams, it is accepted.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: checkpoint, nativeCut: nil)
        await mesh.settle()
        #expect(await mesh.standby.replica(Mesh.subject)?.state.checkpoint == nil)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: rollout, backendSessionID: "rollout-1",
                relativePath: HydrangeaDrillPromotionFromLaneTests.relativeNative),
            for: Mesh.session)
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: checkpoint, nativeCut: nil)
        await mesh.settle()
        #expect(await mesh.standby.replica(Mesh.subject)?.state.checkpoint?.stepIndex == 1)
        #expect(await mesh.standby.replica(Mesh.subject)?.nativeRelativePaths
            == [HydrangeaDrillPromotionFromLaneTests.relativeNative])
    }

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
