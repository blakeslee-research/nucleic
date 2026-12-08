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

    // MARK: - The 1035 soak: five quiet lanes re-attached together every 12 minutes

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

    private static func contents(_ url: URL?) -> Data? {
        url.flatMap { FileManager.default.contents(atPath: $0.path) }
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

}

