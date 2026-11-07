import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5 wave 2 in the node: the owner's lane server and the standby's follower over a fake mesh,
/// on virtual time.
@Suite(.serialized) struct HydrangeaNodeLanesTests {
    private typealias Mesh = LaneTestMesh

    /// Frames a direct sink received, for authorization checks without a follower.
    private actor Sink {
        var frames: [LaneFrame] = []
        func take(_ frame: LaneFrame) -> Bool {
            frames.append(frame)
            return true
        }
    }

    private func ask(
        _ mesh: Mesh, _ request: LaneFollowRequest, peer: String = Mesh.standbyID,
        scope: DeviceScope = .control, relay: Bool = false
    ) async -> [LaneFrame] {
        let sink = Sink()
        await mesh.owner.serve(
            request, from: SyncLanePeer(deviceID: peer, grantedScope: scope, isRelay: relay),
            sink: { await sink.take($0) })
        try? await Task.sleep(for: .milliseconds(30))
        return await sink.frames
    }

    @Test func aStandbyFollowsTheOwnersSessionLaneAndHoldsAConsistentReplica() async throws {
        let mesh = try await Mesh.make(files: [
            "README.md": Data("# lane\n".utf8), "src/app.swift": Data("print(1)\n".utf8),
        ])
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.owner.servedSubjects == [Mesh.subject])
        #expect(await mesh.standbyMatchesOwner())
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)

        // A change goes out on the next 2 s scan (no watcher on this host).
        try mesh.write("src/app.swift", "print(2)\n")
        try mesh.write("src/new.swift", "let n = 1\n")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())

        // A durable step: the change is flushed at once, then the fence is accepted.
        try mesh.write("step-1.txt", "one\n")
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: 17, checkpoint: nil, nativeCut: nil)
        await mesh.settle()
        #expect(await mesh.standbyMatchesOwner())
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(replica.state.checkpoint?.laneOpSeq == replica.cursor?.opSeq)
        #expect(replica.state.checkpoint?.transcriptSeq == 17)
        #expect(await mesh.standby.stats.checkpointsAccepted == 1)
    }

    @Test func onlyTheDesignatedStandbyOrALeaseHolderIsServed() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let standby = LaneFollowRequest(subject: Mesh.subject, role: .standby, ownerGeneration: 1)

        #expect(await ask(mesh, standby, peer: "intruder").first?.end?.reason == .notDesignated)
        #expect(await ask(mesh, LaneFollowRequest(subject: Mesh.subject, role: .follower))
            .first?.end?.reason == .notDesignated)
        #expect(await ask(mesh, standby, scope: .approve).first?.end?.reason == .notDesignated)
        #expect(await ask(mesh, LaneFollowRequest(
            subject: Mesh.subject, role: .standby, ownerGeneration: 2))
            .first?.end?.reason == .ownerChanged)
        #expect(await ask(mesh, LaneFollowRequest(
            subject: .session(sessionID: SessionID(rawValue: "nope")), role: .standby))
            .first?.end?.reason == .sessionGone)
        // The relay carries nothing at all.
        #expect(await ask(mesh, standby, relay: true).isEmpty)
        #expect(await mesh.owner.servedSubjects.isEmpty)

        // A C5 lease holder may follow as `.lease`.
        mesh.ownerDelegate.setLeaseHolders(["vm-host"], for: Mesh.session)
        let lease = await ask(
            mesh, LaneFollowRequest(subject: Mesh.subject, role: .lease), peer: "vm-host")
        #expect(lease.first?.end == nil)
        #expect(lease.first?.reset != nil)
        // The designated standby is served.
        let served = await ask(mesh, standby)
        #expect(served.first?.reset != nil)
    }

    @Test func aShortPartitionResumesByCursorAndALongOneResets() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())

        await mesh.link.setPartitioned(true)
        try mesh.write("during.txt", "while apart\n")
        await mesh.advance(2)   // the owner captures into its ring; the frame finds no one
        await mesh.link.setPartitioned(false)
        await mesh.advance(1)   // the standby sees the owner again and attaches from its cursor
        #expect(await mesh.standbyMatchesOwner())
        #expect(await mesh.owner.servedStats(Mesh.subject)?.cursorResumes == 1)
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)

        // Apart for longer than the owner keeps an unfollowed lane: a new epoch, so a reset.
        await mesh.link.setPartitioned(true)
        try mesh.write("later.txt", "long gap\n")
        for _ in 0..<35 { await mesh.advance(1) }
        #expect(await mesh.owner.servedSubjects.isEmpty)
        await mesh.link.setPartitioned(false)
        await mesh.advance(1)
        let replica = await mesh.standby.replica(Mesh.subject)
        let state = "replica \(String(describing: replica?.cursor)) resetting \(String(describing: replica?.isResetting)) owner \(String(describing: await mesh.owner.servedCursor(Mesh.subject))) stats \(String(describing: await mesh.owner.servedStats(Mesh.subject))) standby \(await mesh.standby.stats) follows \(await mesh.link.follows.count)"
        #expect(await mesh.standbyMatchesOwner(), "\(state)")
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)
        #expect(await mesh.standby.replica(Mesh.subject)?.resetsCompleted == 2)
    }

    @Test func keepalivesFlowAndASilentOwnerIsReattached() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        let framesBefore = await mesh.link.framesDelivered
        await mesh.advance(5)
        // Nothing changed for 5 s: a keepalive went out.
        #expect(await mesh.link.framesDelivered > framesBefore)
        #expect(await mesh.owner.servedStats(Mesh.subject)?.keepalives ?? 0 >= 1)
        #expect(await mesh.standby.stats.stallReattaches == 0)
    }

    @Test func theFrameHandlerIsInstalledOncePerClientGeneration() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        for _ in 0..<3 { await mesh.standby.tick() }
        #expect(mesh.installs.installs == 1)
        mesh.installs.generation = 2           // the client runtime reconnected
        for _ in 0..<3 { await mesh.standby.tick() }
        #expect(mesh.installs.installs == 2)
    }

    @Test func unassigningTheStandbyStopsTheStreamAndDiscardsTheLane() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        let lane = try #require(await mesh.standby.replica(Mesh.subject)).treeRoot
        #expect(FileManager.default.fileExists(atPath: lane.path))
        mesh.standbyDelegate.setCandidates([])
        await mesh.advance(1)
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(!FileManager.default.fileExists(atPath: lane.path))
        // The owner's lane lost its only follower; it is torn down after the grace.
        for _ in 0..<31 { await mesh.advance(1) }
        #expect(await mesh.owner.servedSubjects.isEmpty)
    }

    @Test func aSessionThatGoesAwayEndsItsStreamInsteadOfStreamingDeletes() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        let lane = try #require(await mesh.standby.replica(Mesh.subject)).treeRoot
        // Archived: the host no longer offers the worktree, and the directory is gone.
        mesh.ownerDelegate.setWorktree(nil, for: Mesh.session)
        try FileManager.default.removeItem(atPath: mesh.worktree)
        await mesh.advance(2)
        #expect(await mesh.standby.stats.ends == [.sessionGone])
        #expect(await mesh.owner.servedSubjects.isEmpty)
        #expect(FileManager.default.fileExists(atPath: lane.appendingPathComponent("README.md").path))
    }

    @Test func aWatcherBatchStreamsAfterTheDebounceWithoutWaitingForAScan() async throws {
        let source = HydrangeaPushedTreeChangeSource()
        let mesh = try await Mesh.make(source: source)
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        try mesh.write("hot.txt", "edited\n")
        source.push([HydrangeaTreeChange(path: "hot.txt", kind: .created)], under: mesh.worktree)
        try? await Task.sleep(for: .milliseconds(30))
        // 150 ms quiet on the virtual clock, no tick: the debounce alone sends it.
        mesh.clock.advance(by: .milliseconds(200))
        await mesh.settle()
        #expect(await mesh.standbyMatchesOwner())
    }

    /// The 1033 soak's laneFrame every ~21 s: a reset whose remaining frames take longer than the
    /// 15 s stall allowance to arrive (a multi-MB listing on a slow link) was re-attached at 15 s
    /// forever, because every frame zeroed the back-off; the owner began the reset again each time
    /// and the lane never finished it. Only progress lifts the back-off now.
    @Test func aResetThatArrivesSlowlyIsNotRestartedEveryFifteenSeconds() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        // Only a reset's first frame crosses; the chunk frames behind it and the keepalives do not
        // arrive within the allowance, as on a link still carrying megabytes ahead of them.
        await mesh.link.setFrameFilter { $0.reset != nil ? [$0] : [] }
        await mesh.advance(0)
        for _ in 0..<60 { await mesh.advance(5) }   // 300 s
        let reattaches = await mesh.standby.stats.stallReattaches
        // 15, 30, 60, then 120 s apart: four in 300 s (it was one every 15 s, about twenty).
        #expect(reattaches >= 2 && reattaches <= 5, "\(reattaches)")
        let resets = await mesh.owner.servedStats(Mesh.subject)?.resets ?? 0
        #expect(resets >= 2 && resets <= reattaches + 1, "\(resets)")

        // The counters a soak reads: the owner's resets for the follower, the follower's
        // re-attaches with the last reason.
        let following = try #require(await mesh.standby.laneResetDiagnostics().first)
        #expect(!following.serving)
        #expect(following.reattaches == reattaches)
        #expect(following.lastReattachReason == "stall")
        let serving = try #require(await mesh.owner.laneResetDiagnostics().first)
        #expect(serving.serving)
        #expect(serving.resetsSent == resets)

        // The link catches up (a reconnect: the frames the filter ate are not coming back): the
        // reset completes, the back-off lifts, and the lane is quiet again.
        await mesh.link.setFrameFilter(nil)
        await mesh.link.setPartitioned(true)
        await mesh.advance(1)
        await mesh.link.setPartitioned(false)
        for _ in 0..<6 { await mesh.advance(5) }
        #expect(await mesh.standbyMatchesOwner())
        let settled = await mesh.standby.stats.stallReattaches
        let settledResets = await mesh.owner.servedStats(Mesh.subject)?.resets ?? 0
        for _ in 0..<24 { await mesh.advance(5) }   // 120 s more
        #expect(await mesh.standby.stats.stallReattaches == settled)
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == settledResets)
    }

    @Test func keepalivesOfACaughtUpLaneStillLiftTheStallBackoff() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        // Silence long enough for two stalls (15 s, then 30 s)...
        await mesh.link.setFrameFilter { _ in [] }
        for _ in 0..<12 { await mesh.advance(5) }   // 60 s
        #expect(await mesh.standby.stats.stallReattaches >= 2)
        // ...then the link is back: the re-attach resumes from the cursor (no reset), and the
        // keepalives that follow lift the back-off, so a later silence is allowed 15 s again.
        await mesh.link.setFrameFilter(nil)
        for _ in 0..<30 { await mesh.advance(5) }
        #expect(await mesh.standbyMatchesOwner())
        let before = await mesh.standby.stats.stallReattaches
        await mesh.link.setFrameFilter { _ in [] }
        for _ in 0..<5 { await mesh.advance(5) }   // 25 s: one 15 s stall, not a 120 s wait
        #expect(await mesh.standby.stats.stallReattaches == before + 1)
    }

    @Test func lanesServedFalseKeepsCanFollowLanesOffTheWelcome() throws {
        let base = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canFollowLanes: true)
        let off = base.replacingNodeCapabilities(directPathEnabled: false, transferEnabled: false)
        let json = String(decoding: try JSONEncoder().encode(off), as: UTF8.self)
        #expect(!off.canFollowLanes)
        #expect(!json.contains("canFollowLanes"))
        let on = base.replacingTransferEnabled(false, lanesServed: true)
        #expect(on.canFollowLanes)
        #expect(String(decoding: try JSONEncoder().encode(on), as: UTF8.self)
            .contains("canFollowLanes"))
    }

    @Test func sessionIDsBecomeSafeDirectoryNames() {
        #expect(HydrangeaNodeLanes.directoryName("chat-1_a.b") == "chat-1_a.b")
        #expect(HydrangeaNodeLanes.directoryName("../x") == "x2e2e2f78")
        #expect(HydrangeaNodeLanes.directoryName("..") == "x2e2e")
    }
}
