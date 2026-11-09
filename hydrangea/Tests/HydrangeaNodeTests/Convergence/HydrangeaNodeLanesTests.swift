import Foundation
import Testing
import HydrangeaConvergence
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

    // MARK: - The 1035 soak: five quiet lanes re-attached together every 12 minutes

    /// A quiet owner and follower for an hour of virtual time: keepalives keep the follower
    /// within its allowance, so it never re-attaches, never begins a second reset and never
    /// costs the owner more than its first attach.
    @Test func aQuietPairSeesNoStallReattachesInAnHour() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        for _ in 0..<360 { await mesh.advance(10) }   // one hour
        #expect(await mesh.standby.stats.stallReattaches == 0)
        #expect(await mesh.standby.stats.attaches == 1)
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)
        #expect(await mesh.owner.servedStats(Mesh.subject)?.keepalives ?? 0 >= 300)
        #expect(await mesh.standbyMatchesOwner())
    }

    /// One connection carries every lane: while the owner is delivering another lane's reset
    /// parts, this lane's keepalive is queued behind them, not lost. The follower waits (up to
    /// `stallCeiling`) instead of re-attaching at 15 s, and does re-attach once even that is spent.
    @Test func aQuietLaneBehindAnotherLanesBulkWaitsForTheCeilingNotTheAllowance() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        // Nothing of this lane crosses (its keepalives sit behind the other lane's frames) while
        // the other lane's reset parts keep arriving from the same owner, one per 5 s.
        await mesh.link.setFrameFilter { _ in [] }
        let other = LaneSubject.session(sessionID: SessionID(rawValue: "other-lane"))
        var sequence: UInt64 = 0
        func deliverOtherLanesPart() async {
            sequence += 1
            await mesh.standby.receive(
                LaneFrame(subject: other, epoch: 1, frameSeq: sequence, sealedOps: Data([1])),
                from: Mesh.ownerID)
        }
        for _ in 0..<20 {   // 100 s
            await mesh.advance(5)
            await deliverOtherLanesPart()
        }
        #expect(await mesh.standby.stats.stallReattaches == 0)
        for _ in 0..<6 {   // to 130 s: past the 120 s ceiling
            await mesh.advance(5)
            await deliverOtherLanesPart()
        }
        #expect(await mesh.standby.stats.stallReattaches == 1)
    }

    /// Another lane's keepalives are not evidence: a lane silent beside healthy ones is still
    /// re-attached at its own 15 s allowance.
    @Test func anotherLanesKeepalivesDoNotStretchTheStallAllowance() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        await mesh.link.setFrameFilter { _ in [] }
        let other = LaneSubject.session(sessionID: SessionID(rawValue: "other-lane"))
        var sequence: UInt64 = 0
        for _ in 0..<5 {   // 25 s
            await mesh.advance(5)
            sequence += 1
            await mesh.standby.receive(
                LaneFrame(subject: other, epoch: 1, frameSeq: sequence), from: Mesh.ownerID)
        }
        #expect(await mesh.standby.stats.stallReattaches == 1)
    }

    /// The CAAF084B cycle left no trace: a lane served for two minutes and gone has no follower
    /// record. How its follower attached, ended and was refused is counted per lane and peer and
    /// outlives the lane's teardown.
    @Test func endsRefusalsAndAttachOutcomesOutliveTheLane() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let standby = LaneFollowRequest(subject: Mesh.subject, role: .standby, ownerGeneration: 1)
        #expect(await ask(mesh, standby, peer: "intruder").first?.end?.reason == .notDesignated)
        #expect(await ask(mesh, standby).first?.reset != nil)
        _ = await ask(mesh, LaneFollowRequest(
            subject: Mesh.subject, role: .standby, ownerGeneration: 1, stop: true))
        // Nobody follows it any more: torn down after the grace, ring and epoch with it.
        mesh.clock.advance(by: .seconds(31))
        await mesh.owner.tick()
        #expect(await mesh.owner.servedSubjects.isEmpty)

        let lines = await mesh.owner.laneResetDiagnostics()
        let refused = try #require(lines.first { $0.peer.hasPrefix("intruder") })
        #expect(refused.serving && refused.refused == 1 && refused.ended == 0)
        #expect(refused.lastEnd == "refused:notDesignated:standby")
        let stopped = try #require(lines.first { $0.peer.hasPrefix(Mesh.standbyID) })
        #expect(stopped.serving && stopped.ended == 1 && stopped.refused == 0)
        #expect(stopped.lastEnd == "stop-by-follower")
        #expect(stopped.lastAttach == "reset:first-attach")
        #expect(stopped.summary.contains("ended=1 refused=0 end=stop-by-follower attach=reset:first-attach"))
    }

    /// A follower re-attaching with a cursor the owner's ring still holds is a `resume` in the
    /// counters; its lane ending afterwards names the cause.
    @Test func aCursorReattachIsCountedAsAResume() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        let cursor = try #require(await mesh.standby.replica(Mesh.subject)?.cursor)
        let again = LaneFollowRequest(
            subject: Mesh.subject, role: .standby, ownerGeneration: 1, cursor: cursor)
        _ = await ask(mesh, again)
        _ = await ask(mesh, LaneFollowRequest(
            subject: Mesh.subject, role: .standby, ownerGeneration: 1, stop: true))
        let line = try #require(await mesh.owner.laneResetDiagnostics().first {
            $0.peer.hasPrefix(Mesh.standbyID)
        })
        #expect(line.lastAttach == "resume")
        #expect(line.lastEnd == "stop-by-follower")
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)
    }
}

/// B9 W4, in-place role switches and former-owner backup holds (owner decisions 2026-11-08): a
/// mirror and a standby that swap roles keep their trees, state and cursors, the owner takes the
/// announcement (`laneRoleSwitch`) and resumes both without a reset, restarting the native tail
/// for the new standby; a tree holding what the lane did not write, or an owner without
/// `canSwitchLaneRoles`, drops and reopens as before; and a held session's backups outlive the
/// pruning until they are acknowledged. Driven over the three-Mac mirror mesh on virtual time.
@Suite(.serialized) struct HydrangeaLaneRoleSwitchTests {
    private typealias Mirrors = HydrangeaLaneMirrorTests
    private static let session = SessionID(rawValue: "alpha-lead")
    private static let lane = LaneSubject.session(sessionID: session)
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private static let relative = "projects/alpha/b-1.jsonl"

    /// Routes the followers' announcements to the owner's service, as the mesh's connection does.
    final class Route: @unchecked Sendable {
        private let lock = NSLock()
        private weak var owner: HydrangeaNodeLanes?
        private var announced: [LaneRoleSwitch] = []

        func setOwner(_ lanes: HydrangeaNodeLanes) { lock.withLock { owner = lanes } }
        var sent: [LaneRoleSwitch] { lock.withLock { announced } }

        func send(_ roleSwitch: LaneRoleSwitch, from id: String) async -> Bool {
            guard let owner = lock.withLock({ self.owner }) else { return false }
            lock.withLock { announced.append(roleSwitch) }
            await owner.receiveRoleSwitch(
                roleSwitch, from: SyncLanePeer(deviceID: id, grantedScope: .control))
            return true
        }
    }

    /// The mirror mesh with the owner's native file, both followers eligible for a mirror, and,
    /// with `switches`, every follower's announcements routed to the owner (the owner advertises
    /// `canSwitchLaneRoles`). The standby follows unstaged and the mirror under `.lanes/`, so each
    /// one's lane path is its tree in either role.
    private static func mesh(
        switches: Bool, native whole: Data
    ) async throws -> (Mirrors.Mesh, Route) {
        let route = Route()
        let mesh = try await Mirrors.Mesh.make(worktrees: ["alpha"], tune: { id, environment in
            guard switches, id != Mirrors.ownerID else { return }
            environment.sendRoleSwitch = { roleSwitch, _ in await route.send(roleSwitch, from: id) }
        })
        route.setOwner(mesh.owner)
        mesh.knobs.setEligible([Mirrors.mirrorID, Mirrors.standbyID])
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        try whole.write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "b-1", relativePath: relative),
            for: session)
        return (mesh, route)
    }

    private static func member(_ mesh: Mirrors.Mesh) -> Mirrors.Member {
        Mirrors.Member(session.rawValue, mesh.path("alpha"), created: 0)
    }

    private static func contents(_ url: URL?) -> Data? {
        url.flatMap { FileManager.default.contents(atPath: $0.path) }
    }

    @Test func aMirrorAndAStandbySwapRolesInPlaceAndTheOwnerResumesBothWithoutAReset()
        async throws
    {
        let whole = Data(repeating: 0x61, count: 16 * 1024) + Data("\n".utf8)
        let (mesh, route) = try await Self.mesh(switches: true, native: whole)
        defer { mesh.cleanup() }
        mesh.publish([Self.member(mesh)])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.followedRole(Self.lane) == .standby)
        #expect(await mesh.mirror.followedRole(Self.lane) == .mirror)
        let standbyTree = try #require(await mesh.standby.replica(Self.lane)?.treeRoot)
        let mirrorTree = try #require(await mesh.mirror.replica(Self.lane)?.treeRoot)
        #expect(await mesh.standby.replica(Self.lane)?.cursor != nil)
        let mirrorCursor = try #require(await mesh.mirror.replica(Self.lane)?.cursor)
        let before = try #require(await mesh.owner.servedStats(Self.lane))
        let sentBefore = (
            standby: await mesh.link.framesTo(Mirrors.standbyID).count,
            mirror: await mesh.link.framesTo(Mirrors.mirrorID).count)

        // The owner elects the third Mac: it becomes the standby, the standby its mirror, each
        // over the tree it holds, announcing the cursor it keeps.
        mesh.publish([Self.member(mesh)], elected: Mirrors.mirrorID)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(Self.lane) == .standby)
        #expect(await mesh.standby.followedRole(Self.lane) == .mirror)
        #expect(await mesh.mirror.replica(Self.lane)?.treeRoot.standardizedFileURL.path
            == mirrorTree.standardizedFileURL.path)
        #expect(await mesh.standby.replica(Self.lane)?.treeRoot.standardizedFileURL.path
            == standbyTree.standardizedFileURL.path)
        let announced = route.sent
        #expect(announced.count == 2)
        #expect(announced.contains {
            $0.previousRole == .mirror && $0.role == .standby && $0.cursor == mirrorCursor
                && $0.deviceID == Mirrors.mirrorID
        })
        #expect(announced.contains { $0.previousRole == .standby && $0.role == .mirror })
        #expect(await mesh.owner.roleSwitchesReceived == 2)

        // Nothing was pulled again: no reset either way, both attaches resumed from the cursor,
        // and no reset frame reached either Mac after the switch.
        let after = try #require(await mesh.owner.servedStats(Self.lane))
        #expect(after.resets == before.resets)
        #expect(after.cursorResumes >= before.cursorResumes + 2)
        let toStandby = Array(await mesh.link.framesTo(Mirrors.standbyID).dropFirst(sentBefore.standby))
        let toMirror = Array(await mesh.link.framesTo(Mirrors.mirrorID).dropFirst(sentBefore.mirror))
        #expect(toStandby.allSatisfy { $0.reset == nil })
        #expect(toMirror.allSatisfy { $0.reset == nil })
        let tip = await mesh.owner.servedCursor(Self.lane)
        #expect(await mesh.mirror.replica(Self.lane)?.cursor == tip)
        #expect(await mesh.standby.replica(Self.lane)?.cursor == tip)

        // The new standby took the whole native file from the restarted tail; the new mirror
        // holds none.
        #expect(Self.contents(await mesh.mirror.replica(Self.lane)?.nativeFile(Self.relative)) == whole)
        #expect(await mesh.standby.replica(Self.lane)?.nativeFile(Self.relative) == nil)

        #expect(mesh.mirrorLog.starting(
            "lane switch: session=alpha-lead mirror->standby in place, cursor kept, drifted=0").count == 1)
        #expect(mesh.standbyLog.starting(
            "lane switch: session=alpha-lead standby->mirror in place, cursor kept, drifted=0").count == 1)
        #expect(await mesh.mirror.roleSwitchesInPlace == 1)
        #expect(await mesh.standby.roleSwitchesInPlace == 1)
        #expect(await mesh.mirror.roleSwitchesReopened == 0)
        // The owner's election would count the new mirror as one for its tie-break.
        #expect(await mesh.owner.servedMirrorHolders()[Self.session] == [Mirrors.standbyID])
    }

    @Test func aTreeHoldingWhatTheLaneDidNotWriteIsReopenedNotSwitchedInPlace() async throws {
        let whole = Data(repeating: 0x62, count: 8 * 1024) + Data("\n".utf8)
        let (mesh, _) = try await Self.mesh(switches: true, native: whole)
        defer { mesh.cleanup() }
        mesh.publish([Self.member(mesh)])
        await mesh.advance(1)
        await mesh.advance(1)
        let mirrorTree = try #require(await mesh.mirror.replica(Self.lane)?.treeRoot)
        #expect(await mesh.mirror.replica(Self.lane)?.cursor != nil)
        try Data("mine\n".utf8).write(to: mirrorTree.appendingPathComponent("local.txt"))
        let before = try #require(await mesh.owner.servedStats(Self.lane))

        mesh.publish([Self.member(mesh)], elected: Mirrors.mirrorID)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(Self.lane) == .standby)
        #expect(mesh.mirrorLog.starting(
            "lane switch: session=alpha-lead mirror->standby reopened: drifted=1 (local.txt)").count == 1)
        #expect(mesh.mirrorLog.starting("lanes: session alpha-lead switches from mirror to standby").count == 1)
        #expect(await mesh.mirror.roleSwitchesReopened == 1)
        #expect(await mesh.mirror.roleSwitchesInPlace == 0)
        // The other Mac's tree was clean: it still switched in place.
        #expect(await mesh.standby.roleSwitchesInPlace == 1)
        // The reopened standby's attach was a reset.
        let after = try #require(await mesh.owner.servedStats(Self.lane))
        #expect(after.resetsByRole[.standby, default: 0] > before.resetsByRole[.standby, default: 0])
    }

    @Test func anOwnerWithoutTheBitIsNeverAnnouncedToAndTheLanesReopen() async throws {
        let whole = Data(repeating: 0x63, count: 8 * 1024) + Data("\n".utf8)
        let (mesh, route) = try await Self.mesh(switches: false, native: whole)
        defer { mesh.cleanup() }
        mesh.publish([Self.member(mesh)])
        await mesh.advance(1)
        await mesh.advance(1)
        mesh.publish([Self.member(mesh)], elected: Mirrors.mirrorID)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(Self.lane) == .standby)
        #expect(await mesh.standby.followedRole(Self.lane) == .mirror)
        #expect(route.sent.isEmpty)
        #expect(await mesh.owner.roleSwitchesReceived == 0)
        #expect(mesh.mirrorLog.starting(
            "lane switch: session=alpha-lead mirror->standby reopened: peer lacks canSwitchLaneRoles")
            .count == 1)
        #expect(mesh.standbyLog.starting(
            "lane switch: session=alpha-lead standby->mirror reopened: peer lacks canSwitchLaneRoles")
            .count == 1)
        // As before W4: the reopened standby resets and holds the whole native file.
        #expect(Self.contents(await mesh.mirror.replica(Self.lane)?.nativeFile(Self.relative)) == whole)
    }

    @Test func aHeldFormerOwnersBackupsOutliveThePruningUntilAcknowledged() async throws {
        let (mesh, _) = try await Self.mesh(switches: true, native: Data("x\n".utf8))
        defer { mesh.cleanup() }
        let fm = FileManager.default
        let directories = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot)
        func backup(_ session: SessionID, ageSeconds: TimeInterval, _ tag: String) throws -> URL {
            let ms = Int64((Self.epoch.timeIntervalSince1970 - ageSeconds) * 1000)
            let call = directories.backups(session).appendingPathComponent("\(ms)-1-\(tag)")
            try fm.createDirectory(at: call, withIntermediateDirectories: true)
            try Data("local edit\n".utf8).write(to: call.appendingPathComponent("notes.txt"))
            return call
        }
        let month: TimeInterval = 30 * 24 * 3600
        let held = try backup(Self.session, ageSeconds: month, "aaaaaaaa")
        let other = SessionID(rawValue: "other-chat")
        let otherStale = try backup(other, ageSeconds: month, "bbbbbbbb")
        let otherFresh = try backup(other, ageSeconds: 60, "cccccccc")

        // This Mac ran the session before: its backups are held, present and to come.
        await mesh.mirror.holdFormerOwnerBackups(Self.session, formerOwner: Mirrors.mirrorID)
        let hold = try #require(directories.backupHold(Self.session))
        #expect(hold.reason == "former-owner-returned")
        #expect(hold.formerOwnerDeviceID == Mirrors.mirrorID)
        #expect(hold.through == nil)
        let listed = await mesh.mirror.formerOwnerBackups()
        #expect(listed.map(\.sessionID) == [Self.session])
        #expect(listed.first?.calls == [held.lastPathComponent])
        #expect(listed.first?.pathCount == 1)
        #expect(listed.first?.bytes == Int64("local edit\n".utf8.count))
        #expect(mesh.mirrorLog.starting("lanes: session alpha-lead's backups are held").count == 1)
        // A second hold leaves the first as it was.
        await mesh.mirror.holdFormerOwnerBackups(Self.session, formerOwner: "someone-else")
        #expect(directories.backupHold(Self.session) == hold)

        // The pruning (14 days) takes the unheld stale backup and leaves the held one.
        await mesh.advance(1)
        #expect(fm.fileExists(atPath: held.path))
        #expect(!fm.fileExists(atPath: otherStale.path))
        #expect(fm.fileExists(atPath: otherFresh.path))

        // Acknowledged: the hold goes, the files stay, and the next pruning takes them.
        #expect(await mesh.mirror.acknowledgeFormerOwnerBackups(Self.session))
        #expect(directories.backupHold(Self.session) == nil)
        #expect(fm.fileExists(atPath: held.path))
        #expect(await mesh.mirror.formerOwnerBackups().isEmpty)
        #expect(await mesh.mirror.acknowledgeFormerOwnerBackups(Self.session) == false)
        await mesh.advance(HydrangeaNodeLanes.mirrorAsidePruneInterval + 1)
        #expect(!fm.fileExists(atPath: held.path))
        #expect(fm.fileExists(atPath: otherFresh.path))
    }

    @Test func discardingHeldBackupsDeletesThemAndTheHold() async throws {
        let (mesh, _) = try await Self.mesh(switches: true, native: Data("x\n".utf8))
        defer { mesh.cleanup() }
        let fm = FileManager.default
        let directories = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot)
        let ms = Int64(Self.epoch.timeIntervalSince1970 * 1000)
        let call = directories.backups(Self.session).appendingPathComponent("\(ms)-4-dddddddd")
        try fm.createDirectory(
            at: call.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("a\n".utf8).write(to: call.appendingPathComponent("src/a.swift"))
        try Data("bb\n".utf8).write(to: call.appendingPathComponent("b.txt"))
        #expect(await mesh.mirror.discardFormerOwnerBackups(Self.session) == false)

        await mesh.mirror.holdFormerOwnerBackups(Self.session, formerOwner: nil)
        #expect(directories.backupHold(Self.session)?.formerOwnerDeviceID == Mirrors.mirrorID)
        #expect(await mesh.mirror.formerOwnerBackups().first?.pathCount == 2)
        #expect(await mesh.mirror.discardFormerOwnerBackups(Self.session))
        #expect(!fm.fileExists(atPath: call.path))
        #expect(directories.backupHold(Self.session) == nil)
        #expect(await mesh.mirror.formerOwnerBackups().isEmpty)
    }
}

/// Canary 1036 (atlas, 17:04-17:09): the host's one connection to atlas sat paused behind 28 MB
/// of lane frames, every quiet lane re-attached twice (`reattach=2 last=stall`), and the live
/// supervisor chat took an 11 MB stale-cursor reset only to be stopped as `unwanted`. The owner
/// starts no new bulk reset into a backlogged connection, a follower takes no stall strike while
/// the owner is delivering other lanes' bulk, settled one-shot follows wait for the launch window
/// and go one at a time while the owner is busy, and a mirror is not stopped mid-reset.
@Suite(.serialized) struct HydrangeaNodeLanesBacklogTests {
    private typealias Mesh = LaneTestMesh
    private typealias Mirrors = HydrangeaLaneMirrorTests

    /// A switch a test flips while the services read it.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool { lock.withLock { stored } }
        func set(_ value: Bool) { lock.withLock { stored = value } }
    }

    private static func lane(_ raw: String) -> LaneSubject {
        .session(sessionID: SessionID(rawValue: raw))
    }

    /// The owner holds a cold attach in its peer's first-reset line while that peer's connection
    /// backlog is past `resetBacklogThreshold`, sends it nothing of the reset, and starts the
    /// reset on the serve tick after the backlog drains.
    @Test func aColdAttachWaitsWhileItsPeersConnectionIsBacklogged() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        // A peer of its own: the process budget is shared with the suites running alongside.
        let peer = "backlogged-mac-1036"
        mesh.ownerDelegate.setLeaseHolders([peer], for: Mesh.session)
        let account = OutboundByteBudget.process.account(peer: peer)
        let backlog = HydrangeaNodeLanes.resetBacklogThreshold + 1_000_000
        account.addInFlight(backlog)
        var drained = false
        defer { if !drained { account.removeInFlight(backlog) } }

        let sink = MirrorFrameSink()
        await mesh.owner.serve(
            LaneFollowRequest(subject: Mesh.subject, role: .lease),
            from: SyncLanePeer(deviceID: peer, grantedScope: .control), sink: sink.sink)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await sink.frames.allSatisfy { $0.reset == nil })
        #expect(await mesh.owner.firstResetState(peer: peer).waiting == [Mesh.subject])

        // Serve ticks while it stays backlogged: still waiting, still nothing of the reset.
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(2))
            await mesh.owner.tick()
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await sink.frames.allSatisfy { $0.reset == nil })
        #expect(await mesh.owner.firstResetState(peer: peer).waiting == [Mesh.subject])

        // Drained: the next serve tick gives it the slot and its reset goes out.
        account.removeInFlight(backlog)
        drained = true
        mesh.clock.advance(by: .seconds(2))
        await mesh.owner.tick()
        await sink.untilFrames(1)
        #expect(await sink.frames.contains { $0.reset != nil })
        #expect(await mesh.owner.firstResetState(peer: peer).waiting.isEmpty)
    }

    /// Two cold attaches a backlog held come back one at a time once it drains: one reset starts
    /// on the first serve tick, the other only once that one has sent its first part, each
    /// release said once. Released together they refilled the connection that had just emptied
    /// (the soak's slow follower, closed as a slow consumer right after its drain).
    @Test func resetsHeldByABacklogResumeOneAtATime() async throws {
        let mesh = try await Mirrors.Mesh.make(worktrees: ["alpha", "beta"])
        defer { mesh.cleanup() }
        // A peer of its own: the process budget is shared with the suites running alongside.
        let peer = "stagger-mac-1036"
        mesh.knobs.setEligible([Mirrors.mirrorID, peer])
        mesh.publish([
            Mirrors.Member("alpha-lead", mesh.path("alpha"), created: 0),
            Mirrors.Member("beta-lead", mesh.path("beta"), created: 1),
        ])
        let account = OutboundByteBudget.process.account(peer: peer)
        let backlog = HydrangeaNodeLanes.resetBacklogThreshold + 1_000_000
        account.addInFlight(backlog)
        var drained = false
        defer { if !drained { account.removeInFlight(backlog) } }

        let alpha = MirrorFrameSink()
        let beta = MirrorFrameSink()
        await mesh.owner.serve(
            Mirrors.mirrorRequest("alpha-lead"), from: Mirrors.peer(peer), sink: alpha.sink)
        await mesh.owner.serve(
            Mirrors.mirrorRequest("beta-lead"), from: Mirrors.peer(peer), sink: beta.sink)
        try? await Task.sleep(for: .milliseconds(30))
        func started(_ sink: MirrorFrameSink) async -> Bool {
            await sink.frames.contains { $0.reset != nil }
        }
        let heldAlpha = await started(alpha)
        let heldBeta = await started(beta)
        #expect(!heldAlpha && !heldBeta)
        #expect(await mesh.owner.firstResetState(peer: peer).waiting.count == 2)

        let resumed = "lanes: resumed reset for \(peer.prefix(16)) after backlog hold"
        account.removeInFlight(backlog)
        drained = true
        mesh.clock.advance(by: .seconds(2))
        await mesh.owner.tick()
        try? await Task.sleep(for: .milliseconds(30))
        let firstAlpha = await started(alpha)
        let firstBeta = await started(beta)
        #expect(firstAlpha != firstBeta, "not exactly one reset started on the drain")
        #expect(mesh.ownerLog.starting(resumed).count == 1)
        #expect(await mesh.owner.firstResetState(peer: peer).waiting.count == 1)

        // That one sent its first part: the next serve tick lets the other go.
        mesh.clock.advance(by: .seconds(2))
        await mesh.owner.tick()
        try? await Task.sleep(for: .milliseconds(30))
        let nowAlpha = await started(alpha)
        let nowBeta = await started(beta)
        #expect(nowAlpha && nowBeta)
        #expect(mesh.ownerLog.starting(resumed).count == 2)
        #expect(await mesh.owner.firstResetState(peer: peer).waiting.isEmpty)
    }

    /// Another lane's bulk frames arriving 20 s apart (one 2.8 MB frame at a time over a paused
    /// connection) while this lane hears nothing: the old 15 s age rule lapsed between them and
    /// the lane re-attached at 15 s, then 30 s. Bulk arriving during its silence holds it to the
    /// ceiling, and the re-attach at the ceiling takes no strike: the next silence, with no bulk
    /// flowing, is allowed 15 s again, not 30.
    @Test func noStallStrikeWhileASiblingLaneOfTheOwnerIsDeliveringBulk() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        await mesh.link.setFrameFilter { _ in [] }
        let other = Self.lane("other-lane-1036")
        var sequence: UInt64 = 0
        func deliverOtherLanesBulk() async {
            sequence += 1
            await mesh.standby.receive(
                LaneFrame(subject: other, epoch: 1, frameSeq: sequence, sealedOps: Data([1])),
                from: Mesh.ownerID)
        }
        await deliverOtherLanesBulk()
        for round in 1...20 {   // 100 s, the other lane's bulk every 20 s
            await mesh.advance(5)
            if round % 4 == 0 { await deliverOtherLanesBulk() }
        }
        #expect(await mesh.standby.stats.stallReattaches == 0)
        for _ in 0..<6 { await mesh.advance(5) }   // to 130 s: past the ceiling, no more bulk
        #expect(await mesh.standby.stats.stallReattaches == 1)
        // 15 s after that re-attach, not 30: the ceiling's re-attach took no strike.
        for _ in 0..<3 { await mesh.advance(5) }   // to 145 s
        #expect(await mesh.standby.stats.stallReattaches == 2)
    }

    /// A settled group's one-shot follow waits while the launch window is busy, and starts once
    /// it is quiet; the wait is said once.
    @Test func aSettledOneShotWaitsForTheLaunchWindow() async throws {
        let quiet = Flag(false)
        let mesh = try await Mirrors.Mesh.make(worktrees: ["alpha"], tune: { id, environment in
            if id == Mirrors.mirrorID { environment.launchWindowQuiet = { quiet.value } }
        })
        defer { mesh.cleanup() }
        let lane = Self.lane("alpha-lead")
        mesh.publish([Mirrors.Member("alpha-lead", mesh.path("alpha"), created: 0, status: .finished)])
        for _ in 0..<4 { await mesh.advance(1) }
        #expect(await mesh.link.followsFrom(Mirrors.mirrorID).filter { $0.subject == lane }.isEmpty)
        #expect(await mesh.mirror.followedRole(lane) == nil)
        #expect(mesh.mirrorLog.starting(
            "lanes: deferred one-shot for \(Mirrors.ownerLabel): launch window busy").count == 1)

        quiet.set(true)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.link.followsFrom(Mirrors.mirrorID)
            .contains { $0.subject == lane && !$0.stop })
    }

    /// Two settled groups of one owner: with the owner delivering bulk to this host, one one-shot
    /// starts and the other waits for it (the cap is one), and the wait is said.
    @Test func settledOneShotsGoOneAtATimeWhileTheOwnerDeliversBulk() async throws {
        let mesh = try await Mirrors.Mesh.make(worktrees: ["alpha", "beta"])
        defer { mesh.cleanup() }
        mesh.publish([
            Mirrors.Member("alpha-lead", mesh.path("alpha"), created: 0, status: .finished),
            Mirrors.Member("beta-lead", mesh.path("beta"), created: 1, status: .finished),
        ])
        // Another lane's reset part from the owner just landed here: its connection is busy.
        await mesh.mirror.receive(
            LaneFrame(subject: Self.lane("noise-1036"), epoch: 1, frameSeq: 1, sealedOps: Data([1])),
            from: Mirrors.ownerID)
        mesh.clock.advance(by: .seconds(1))
        await mesh.mirror.tick()
        await mesh.settle()
        let asked = Set(await mesh.link.followsFrom(Mirrors.mirrorID).filter { !$0.stop }.map(\.subject))
        #expect(asked.count == 1, "\(asked)")
        #expect(mesh.mirrorLog.starting(
            "lanes: deferred one-shot for \(Mirrors.ownerLabel): owner delivering bulk").count == 1)
    }

    /// The CAAF084B waste: a mirror whose reset is in flight when its group settles (a live chat
    /// between turns) is not stopped as unwanted, even with no new one-shot allowed; it finishes
    /// as the group's one-shot. A session that leaves the ledger is still stopped, and says why.
    @Test func aMirrorMidResetIsNotStoppedAsUnwanted() async throws {
        let quiet = Flag(true)
        let ownerBudget = OutboundByteBudget()
        let mesh = try await Mirrors.Mesh.make(worktrees: ["alpha"], tune: { id, environment in
            if id == Mirrors.ownerID { environment.outboundBudget = ownerBudget }
            if id == Mirrors.mirrorID { environment.launchWindowQuiet = { quiet.value } }
        })
        defer { mesh.cleanup() }
        let lane = Self.lane("alpha-lead")
        // The owner's connection to the mirror is backlogged: its first reset is held, so the
        // mirror stays attached with no cursor, its reset in flight.
        let backlog = HydrangeaNodeLanes.resetBacklogThreshold + 1_000_000
        let account = ownerBudget.account(peer: Mirrors.mirrorID)
        account.addInFlight(backlog)
        defer { account.removeInFlight(backlog) }
        mesh.publish([Mirrors.Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane) == .mirror)
        #expect(await mesh.mirror.replica(lane)?.cursor == nil)
        #expect(mesh.ownerLog.starting(
            "lanes: deferred reset for \(Mirrors.mirrorID): connection backlog \(backlog) B").count == 1)

        // The chat finishes its turn, and no new one-shot may start: the mirror is kept.
        quiet.set(false)
        mesh.publish([Mirrors.Member("alpha-lead", mesh.path("alpha"), created: 0, status: .finished)])
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(1))
            await mesh.mirror.tick()
        }
        await mesh.settle()
        #expect(await mesh.mirror.followedRole(lane) == .mirror)
        #expect(await mesh.link.followsFrom(Mirrors.mirrorID)
            .filter { $0.subject == lane && $0.stop }.isEmpty)
        #expect(mesh.mirrorLog.starting("lanes: stop session alpha-lead unwanted").isEmpty)

        // Archived (gone from the ledger): stopped, reset or not, and the reason is logged.
        mesh.publish([], gone: [SessionID(rawValue: "alpha-lead")])
        mesh.clock.advance(by: .seconds(1))
        await mesh.mirror.tick()
        await mesh.settle()
        #expect(await mesh.mirror.followedRole(lane) == nil)
        #expect(await mesh.link.followsFrom(Mirrors.mirrorID)
            .contains { $0.subject == lane && $0.stop })
        #expect(mesh.mirrorLog.starting(
            "lanes: stop session alpha-lead unwanted: the session left the ledger").count == 1)
    }
}

/// Canary 1036b (octopus, `session:CAAF084B>291d146d`, every 12 min 02 s): the elected standby's
/// reset was a 1.5 MB listing and then the chunk fill, minutes of it over AWDL. The owner's lanes
/// reported progress only while listing parts were left, so the election set the standby aside at
/// its 120 s grace; the standby, no longer named, stopped as unwanted and threw tree and state away,
/// and its re-election started over at `reset:first-attach`. The owner now reports the chunk fill
/// as progress, and a standby mid-reset is kept through a pass that names nobody.
@Suite(.serialized) struct HydrangeaNodeLanesStandbyResetHoldTests {
    private typealias Mesh = LaneTestMesh

    /// The slow link: the reset's listing and header-only frames cross; every frame carrying chunk
    /// bytes waits here until the test lets it land.
    final class HeldChunkFrames: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [LaneFrame] = []
        private var holding = true
        func filter(_ frame: LaneFrame) -> [LaneFrame] {
            lock.withLock {
                guard holding, frame.reset == nil, frame.sealedOps != nil else { return [frame] }
                held.append(frame)
                return []
            }
        }
        var count: Int { lock.withLock { held.count } }
        /// Stops holding, and hands back what was held, in order.
        func release() -> [LaneFrame] {
            lock.withLock {
                holding = false
                defer { held.removeAll() }
                return held
            }
        }
    }

    private static func candidate(standby: String?) -> HydrangeaStandbyCandidate {
        HydrangeaStandbyCandidate(
            sessionID: Mesh.session, ownerDeviceID: Mesh.ownerID, ownerGeneration: 1, complete: true,
            projectUUID: Mesh.projectUUID, branch: "nucleic/lane-chat", standbyDeviceID: standby)
    }

    /// The owner's election names nobody for one pass at the 120 s grace (its only peer set aside
    /// for the pass) and the standby again on the next: what the owner's summary said every 12
    /// minutes. Forty files make the chunk fill, which stays in flight past the grace.
    private func setAsideForOnePass(_ mesh: Mesh) async {
        mesh.standbyDelegate.setCandidates([Self.candidate(standby: nil)])
        mesh.ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: Mesh.session, path: mesh.worktree, branch: "nucleic/lane-chat",
                projectUUID: Mesh.projectUUID, ownerGeneration: 1, standbyDeviceID: nil),
            for: Mesh.session)
        await mesh.advance(2)
        mesh.standbyDelegate.setCandidates([Self.candidate(standby: Mesh.standbyID)])
        mesh.ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: Mesh.session, path: mesh.worktree, branch: "nucleic/lane-chat",
                projectUUID: Mesh.projectUUID, ownerGeneration: 1, standbyDeviceID: Mesh.standbyID),
            for: Mesh.session)
        await mesh.advance(2)
    }

    private static func fortyFiles() -> [String: Data] {
        var files: [String: Data] = [:]
        for index in 0..<40 {
            files["parts/part-\(index).bin"] = Data((0..<8_192).map {
                UInt8(truncatingIfNeeded: $0 &* (index * 2 + 3) &+ index)
            })
        }
        return files
    }

    @Test func aSlowStandbyResetIsKeptThroughAOnePassSetAsideAndResumesWithoutAFirstAttach()
        async throws
    {
        let mesh = try await Mesh.make(files: Self.fortyFiles(), pin: nil, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let held = HeldChunkFrames()
        await mesh.link.setFrameFilter { held.filter($0) }
        await mesh.advance(0)
        await mesh.advance(1)
        // The listing landed and the standby asked for the chunks; they are on the slow link.
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let tree = replica.treeRoot
        #expect(replica.cursor == nil)
        #expect(held.count >= 1)

        // The owner reports the standby's reset as progressing during the chunk fill, though no
        // listing part is left (the 1036 owner reported nothing here).
        let progress = await mesh.owner.servedResetProgress()
        #expect(progress[Mesh.session]?[Mesh.standbyID] != nil)
        let facts = await mesh.owner.servedResetFacts(Mesh.session, peer: Mesh.standbyID) ?? ""
        #expect(facts.contains("lane reset: listing out, chunk fill until applied"), "\(facts)")
        #expect(facts.contains("resets begun 1"), "\(facts)")

        // To the grace: keepalives keep crossing, the chunks do not.
        for _ in 0..<30 { await mesh.advance(4) }
        #expect(await mesh.standby.replica(Mesh.subject)?.cursor == nil)
        #expect(await mesh.standby.stats.stallReattaches == 0)

        // The owner names nobody for a pass, then the standby again: it is kept, tree and state,
        // and sends no stop.
        await setAsideForOnePass(mesh)
        let kept = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(kept === replica)
        #expect(FileManager.default.fileExists(atPath: tree.path))
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)

        // The chunks land: the same reset completes, no second reset and no second first attach.
        for frame in held.release() { await mesh.standby.receive(frame, from: Mesh.ownerID) }
        for _ in 0..<3 { await mesh.advance(2) }
        #expect(await mesh.standbyMatchesOwner())
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)
        let follows = await mesh.link.follows.filter { !$0.stop }
        #expect(follows.filter { $0.cursor == nil }.count == 1, "\(follows.map(\.cursor))")
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)
    }

    /// The hold is bounded: a standby nobody names again is stopped after
    /// `unwantedResetHoldLimit`, and one whose session left the ledger at once.
    @Test func anUnnamedStandbyMidResetIsStoppedAfterTheHoldOrWhenItsSessionGoes() async throws {
        let mesh = try await Mesh.make(files: Self.fortyFiles(), pin: nil, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let held = HeldChunkFrames()
        await mesh.link.setFrameFilter { held.filter($0) }
        await mesh.advance(0)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(Mesh.subject)?.cursor == nil)
        mesh.standbyDelegate.setCandidates([Self.candidate(standby: nil)])
        await mesh.advance(2)
        #expect(await mesh.standby.replica(Mesh.subject) != nil)
        // Held while unnamed, up to the limit, then stopped and discarded.
        let limit = Int(HydrangeaNodeLanes.unwantedResetHoldLimit)
        for _ in 0..<(limit / 10 - 1) { await mesh.advance(10) }
        #expect(await mesh.standby.replica(Mesh.subject) != nil)
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)
        for _ in 0..<3 { await mesh.advance(10) }
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(await mesh.link.follows.contains { $0.stop })

        // Gone from the ledger: no hold at all.
        let other = try await Mesh.make(files: Self.fortyFiles(), pin: nil, elected: Mesh.standbyID)
        defer { other.cleanup() }
        let otherHeld = HeldChunkFrames()
        await other.link.setFrameFilter { otherHeld.filter($0) }
        await other.advance(0)
        await other.advance(1)
        #expect(await other.standby.replica(Mesh.subject)?.cursor == nil)
        other.standbyDelegate.setCandidates([])
        await other.advance(2)
        #expect(await other.standby.replica(Mesh.subject) == nil)
        #expect(await other.link.follows.contains { $0.stop })
    }
}

/// Canary 1037 (CAAF084B to atlas): the 36-frame reset completed and was acked; the owner's
/// election, seeing no coverage yet, named nobody for a pass; atlas stopped the lane as unwanted
/// (the 1036b hold covered only a reset in flight), threw tree and cursor away, and the
/// re-election reset it from the start. A standby with a complete replica is now held the same
/// way, and says whether its lane counts as coverage.
@Suite(.serialized) struct HydrangeaNodeLanesCompleteReplicaHoldTests {
    private typealias Mesh = LaneTestMesh

    private static func candidate(standby: String?) -> HydrangeaStandbyCandidate {
        HydrangeaStandbyCandidate(
            sessionID: Mesh.session, ownerDeviceID: Mesh.ownerID, ownerGeneration: 1, complete: true,
            projectUUID: Mesh.projectUUID, branch: "nucleic/lane-chat", standbyDeviceID: standby)
    }

    private static func name(_ mesh: Mesh, standby: String?) {
        mesh.standbyDelegate.setCandidates([candidate(standby: standby)])
        mesh.ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: Mesh.session, path: mesh.worktree, branch: "nucleic/lane-chat",
                projectUUID: Mesh.projectUUID, ownerGeneration: 1, standbyDeviceID: standby),
            for: Mesh.session)
    }

    private static func fortyFiles() -> [String: Data] {
        var files: [String: Data] = [:]
        for index in 0..<40 {
            files["parts/part-\(index).bin"] = Data((0..<8_192).map {
                UInt8(truncatingIfNeeded: $0 &* (index * 2 + 5) &+ index)
            })
        }
        return files
    }

    @Test func anUnnamedStandbyWithACompleteReplicaIsKeptAndResumesByCursor() async throws {
        let mesh = try await Mesh.make(pin: nil, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        await mesh.advance(0)
        await mesh.advance(1)
        #expect(await mesh.standbyMatchesOwner())
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let tree = replica.treeRoot
        #expect(replica.cursor != nil)
        #expect(await mesh.standby.coverageDiagnosis(Mesh.session) == "covering session lane-chat gen=1")

        // The owner names nobody for a pass (1037: its election set the standby aside with its
        // coverage not in yet): the complete replica is kept, tree, state and cursor, and no stop
        // goes out.
        Self.name(mesh, standby: nil)
        await mesh.advance(2)
        let kept = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(kept === replica)
        #expect(kept.cursor != nil)
        #expect(FileManager.default.fileExists(atPath: tree.path))
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)
        let held = await mesh.standby.coverageDiagnosis(Mesh.session) ?? ""
        #expect(held.hasPrefix("not covering session lane-chat: no longer named its standby here (held "),
                "\(held)")

        // Named again: the same lane carries on from its cursor; no second reset, no stop.
        Self.name(mesh, standby: Mesh.standbyID)
        for _ in 0..<3 { await mesh.advance(2) }
        #expect(await mesh.standbyMatchesOwner())
        #expect(await mesh.standby.replica(Mesh.subject) === replica)
        #expect(replica.resetsCompleted == 1)
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)
        #expect(await mesh.link.follows.filter { !$0.stop && $0.cursor == nil }.count == 1)
        #expect(await mesh.standby.coverageDiagnosis(Mesh.session) == "covering session lane-chat gen=1")
    }

    @Test func anUnnamedCompleteStandbyIsStoppedAfterTheHoldOrAtOnceWhenItsSessionGoes() async throws {
        let mesh = try await Mesh.make(pin: nil, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        await mesh.advance(0)
        await mesh.advance(1)
        let tree = try #require(await mesh.standby.replica(Mesh.subject)).treeRoot
        #expect(await mesh.standby.replica(Mesh.subject)?.cursor != nil)
        mesh.standbyDelegate.setCandidates([Self.candidate(standby: nil)])
        await mesh.advance(2)
        #expect(await mesh.standby.replica(Mesh.subject) != nil)
        // Held while unnamed, up to the limit, then stopped and discarded.
        let limit = Int(HydrangeaNodeLanes.unwantedResetHoldLimit)
        for _ in 0..<(limit / 10 - 1) { await mesh.advance(10) }
        #expect(await mesh.standby.replica(Mesh.subject) != nil)
        #expect(await mesh.link.follows.filter(\.stop).isEmpty)
        for _ in 0..<3 { await mesh.advance(10) }
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(await mesh.link.follows.contains { $0.stop })
        #expect(!FileManager.default.fileExists(atPath: tree.path))

        // Gone from the ledger: no hold at all.
        let other = try await Mesh.make(pin: nil, elected: Mesh.standbyID)
        defer { other.cleanup() }
        await other.advance(0)
        await other.advance(1)
        #expect(await other.standby.replica(Mesh.subject)?.cursor != nil)
        other.standbyDelegate.setCandidates([])
        await other.advance(2)
        #expect(await other.standby.replica(Mesh.subject) == nil)
        #expect(await other.link.follows.contains { $0.stop })
    }

    @Test func theStandbySaysWhetherItsLaneCountsAsCoverageAndTheOwnerSeesTheAck() async throws {
        let mesh = try await Mesh.make(files: Self.fortyFiles(), pin: nil, elected: Mesh.standbyID)
        defer { mesh.cleanup() }
        let held = HydrangeaNodeLanesStandbyResetHoldTests.HeldChunkFrames()
        await mesh.link.setFrameFilter { held.filter($0) }
        await mesh.advance(0)
        await mesh.advance(1)
        // Mid-reset: no cursor yet, so no coverage, and the owner has no ack.
        #expect(await mesh.standby.replica(Mesh.subject)?.cursor == nil)
        let midReset = await mesh.standby.coverageDiagnosis(Mesh.session) ?? ""
        #expect(midReset.hasPrefix("not covering session lane-chat: cursor nil"), "\(midReset)")
        _ = await mesh.owner.servedResetProgress()
        #expect(await mesh.owner.servedResetAcks()[Mesh.session]?[Mesh.standbyID] == nil)

        // The chunks land and the standby acks the reset: it covers at generation 1, and the
        // owner's next sample records the ack the elector waits on.
        for frame in held.release() { await mesh.standby.receive(frame, from: Mesh.ownerID) }
        for _ in 0..<3 { await mesh.advance(2) }
        #expect(await mesh.standbyMatchesOwner())
        #expect(await mesh.standby.coverageDiagnosis(Mesh.session) == "covering session lane-chat gen=1")
        #expect(await mesh.standby.coverageState.covered == [HydrangeaStandbyCoverage(
            sessionID: Mesh.session, ownerDeviceID: Mesh.ownerID, ownerGeneration: 1)])
        #expect(await mesh.standby.coverageState.shared.isEmpty)
        _ = await mesh.owner.servedResetProgress()
        let acked = await mesh.owner.servedResetAcks()[Mesh.session]?[Mesh.standbyID]
        #expect(acked != nil)
        // Sampled again with nothing new: the ack keeps its time.
        await mesh.advance(2)
        _ = await mesh.owner.servedResetProgress()
        #expect(await mesh.owner.servedResetAcks()[Mesh.session]?[Mesh.standbyID] == acked)
        let facts = await mesh.owner.servedResetFacts(Mesh.session, peer: Mesh.standbyID) ?? ""
        #expect(facts.contains("lane reset: none"), "\(facts)")

        // A lane that is no standby says nothing.
        #expect(await mesh.standby.coverageDiagnosis(SessionID(rawValue: "nope")) == nil)
    }
}
