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
