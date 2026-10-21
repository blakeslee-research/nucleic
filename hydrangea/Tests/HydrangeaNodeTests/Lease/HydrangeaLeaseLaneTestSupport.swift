import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces

@testable import HydrangeaNode

// C5 P5's fake mesh: the lease fake mesh (a grantor node, a real SyncHost, a borrower over an
// in-memory pipe) with the lane service on both ends. The owner (the borrower's device) serves its
// session worktree's lane and follows the lease's write-back lane; the grantor follows the session
// lane as `.lease` and serves the write-back lane. The two lane services reach each other through
// `LeaseLaneLink`, a lane wire that can be cut in either direction.

/// The wire between the owner's and the grantor's lane services.
actor LeaseLaneLink {
    private var services: [String: HydrangeaNodeLanes] = [:]
    private var cutDirections: Set<String> = []
    private(set) var framesDelivered = 0

    func register(_ service: HydrangeaNodeLanes, as deviceID: String) {
        services[deviceID] = service
    }

    /// Frames, follows and acks going from `from` to `to` are lost (the sink reports the
    /// connection gone) until healed.
    func cut(from: String, to: String) { cutDirections.insert("\(from)>\(to)") }
    /// Both directions at once: the two hosts are disconnected from each other's lane service.
    func sever(_ a: String, _ b: String) {
        cut(from: a, to: b)
        cut(from: b, to: a)
    }
    func heal() { cutDirections.removeAll() }
    func isCut(from: String, to: String) -> Bool { cutDirections.contains("\(from)>\(to)") }

    // The reorder the real wire allows (C5 P9): the grantor's write-back frames and its forward
    // acks travel on different connections. While held, a write-back frame is accepted by the
    // sink (the grantor sees it handed off) but does not arrive until released, so the forward
    // ack, which goes on the other connection, overtakes it.
    private var holdingWriteBack = false
    private var heldWriteBack: [(frame: LaneFrame, from: String, to: String)] = []
    func holdWriteBackFrames() { holdingWriteBack = true }
    var heldWriteBackCount: Int { heldWriteBack.count }
    func releaseWriteBackFrames() async {
        holdingWriteBack = false
        let pending = heldWriteBack
        heldWriteBack = []
        for item in pending { _ = await deliver(item.frame, from: item.from, to: item.to) }
    }

    func follow(_ request: LaneFollowRequest, from: String, to: String) async -> Bool {
        guard !isCut(from: from, to: to), let service = services[to] else { return false }
        await service.serve(
            request, from: SyncLanePeer(deviceID: from, grantedScope: .control),
            sink: { [weak self] frame in await self?.deliver(frame, from: to, to: from) ?? false })
        return true
    }

    func deliver(_ frame: LaneFrame, from: String, to: String) async -> Bool {
        guard !isCut(from: from, to: to), let service = services[to] else { return false }
        if holdingWriteBack, case .lease = frame.subject {
            heldWriteBack.append((frame, from, to))
            return true
        }
        framesDelivered += 1
        await service.receive(frame, from: from)
        return true
    }

    func ack(_ ack: LaneAck, from: String, to: String) async -> Bool {
        guard !isCut(from: from, to: to), let service = services[to] else { return false }
        await service.receiveAck(ack, from: SyncLanePeer(deviceID: from, grantedScope: .control))
        return true
    }
}

/// A leased session on the fake mesh: the owner's worktree, both lane services, the borrower.
struct LeaseLaneMesh {
    typealias F = LeaseNodeFixtures
    static let projectUUID = LaneTestMesh.projectUUID

    let lease: LeaseTestMesh
    let clock: HydrangeaDrillVirtualClock
    let link: LeaseLaneLink
    let stamps: HydrangeaLeaseGrantorStamps
    /// The borrower's first connection to the grantor; `box` holds whichever one is current.
    let client: SyncClient
    let box: LeaseClientBox
    let borrower: HydrangeaLeaseBorrower
    let ownerDelegate: LaneTestDelegate
    let grantorDelegate: LaneTestDelegate
    let ownerLanes: HydrangeaNodeLanes
    let grantorLanes: HydrangeaNodeLanes
    let container: String
    /// The owner's session worktree.
    let ownerTree: String

    /// `grantorIsStandby`: the grantor is also the session's standby, so its one follow of the
    /// session lane is the standby's and the lease shares it.
    /// `holdWriteBack`: while it reads true the owner follows no write-back lane (C5 P8's
    /// first-reset adoption tests let the guest and the owner both write first).
    /// `stampsOff`: while it reads true the owner ignores the grantor's causal stamps and keeps the
    /// older rule (an ack alone moves the baseline), so a test can show the race the stamp closes.
    static func make(
        presenceProbe: (@Sendable (String) async -> HydrangeaRelayPresenceProbeResult)? = nil,
        grantorIsStandby: Bool = false, holdWriteBack: LeaseBox<Bool>? = nil,
        stampsOff: LeaseBox<Bool>? = nil,
        borrowerProbe: @escaping HydrangeaLeaseBorrower.Probe = HydrangeaLeaseBorrower.noProbe,
        runServing: (any WorkspaceLeaseServing)? = nil
    ) async throws -> LeaseLaneMesh {
        let lease = try await LeaseTestMesh.make(presenceProbe: presenceProbe, runServing: runServing)
        let clock = lease.clock
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lease-lane-mesh-\(UUID().uuidString)")
        let ownerTree = (container as NSString).appendingPathComponent("owner-worktree")
        try FileManager.default.createDirectory(atPath: ownerTree, withIntermediateDirectories: true)
        try await GitRunner().checked(["init", "-q", "-b", "nucleic/lease-chat"], in: ownerTree)
        try Data("# leased\n".utf8).write(
            to: URL(fileURLWithPath: ownerTree).appendingPathComponent("README.md"))

        let client = try await lease.connect()
        let box = LeaseClientBox(client)
        let stamps = HydrangeaLeaseGrantorStamps()
        // The owner's parked write-back conflicts, as the node reads them for a completion note.
        let ownerRef = LeaseBox<HydrangeaNodeLanes?>(nil)
        let borrower = lease.borrower(
            via: box, probe: borrowerProbe, stamps: stamps,
            parkedPaths: { leaseID, after, through in
                guard let lanes = ownerRef.value else { return [] }
                let paths = await lanes.leaseParkedEdits().filter {
                    $0.provenance.leaseID == leaseID && $0.provenance.opSeq > after
                        && $0.provenance.opSeq <= through
                }.map(\.path)
                return Array(Set(paths)).sorted()
            })
        let link = LeaseLaneLink()
        let ownerDelegate = LaneTestDelegate()
        let grantorDelegate = LaneTestDelegate()
        ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: F.session, path: ownerTree, branch: "nucleic/lease-chat",
                projectUUID: projectUUID, ownerGeneration: 1,
                standbyDeviceID: grantorIsStandby ? F.grantorID : nil),
            for: F.session)
        if grantorIsStandby {
            grantorDelegate.setCandidates([HydrangeaStandbyCandidate(
                sessionID: F.session, ownerDeviceID: F.borrowerID, ownerGeneration: 1,
                complete: true, projectUUID: projectUUID, branch: "nucleic/lease-chat",
                standbyDeviceID: F.grantorID)])
        }

        func environment(
            local: String, peer: String, delegate: LaneTestDelegate, root: String
        ) -> HydrangeaNodeLanesEnvironment {
            HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { local },
                standbyDeviceID: { nil },
                laneKey: { _, _ in LaneTestMesh.key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent(root)),
                connectedPeerIDs: {
                    let outbound = await link.isCut(from: local, to: peer)
                    let inbound = await link.isCut(from: peer, to: local)
                    return outbound || inbound ? [] : [peer]
                },
                sendFollow: { request, to in await link.follow(request, from: local, to: to) },
                sendAck: { ack, to in await link.ack(ack, from: local, to: to) },
                installFrameHandler: { $0 ?? 1 },
                log: { _ in })
        }
        var ownerEnvironment = environment(
            local: F.borrowerID, peer: F.grantorID, delegate: ownerDelegate, root: "owner-convergence")
        ownerEnvironment.leaseGrantorIDs = { stamps.grantorIDs(for: $0) }
        // The borrower half of `HydrangeaNode.leaseLanePort()`, over the test's borrower.
        ownerEnvironment.leaseLanes = HydrangeaLeaseLanePort(
            borrowed: { holdWriteBack?.value == true ? [] : await borrower.laneBorrows() },
            writeBackApplied: { leaseID, opSeq in
                await borrower.writeBackApplied(leaseID: leaseID, through: opSeq)
            },
            writeBackCover: { leaseID, forward in
                if stampsOff?.value == true { return .unstamped }
                return await borrower.writeBackCover(leaseID: leaseID, forward: forward)
            })
        var grantorEnvironment = environment(
            local: F.grantorID, peer: F.borrowerID, delegate: grantorDelegate,
            root: "grantor-convergence")
        // The grantor half is the node's own wiring: the production port.
        grantorEnvironment.leaseLanes = await lease.node.leaseLanePort()
        let ownerLanes = HydrangeaNodeLanes(environment: ownerEnvironment)
        ownerRef.set(ownerLanes)
        let grantorLanes = HydrangeaNodeLanes(environment: grantorEnvironment)
        await link.register(ownerLanes, as: F.borrowerID)
        await link.register(grantorLanes, as: F.grantorID)
        await lease.node.installLaneServiceForTesting(grantorLanes)
        return LeaseLaneMesh(
            lease: lease, clock: clock, link: link, stamps: stamps, client: client, box: box,
            borrower: borrower, ownerDelegate: ownerDelegate, grantorDelegate: grantorDelegate,
            ownerLanes: ownerLanes, grantorLanes: grantorLanes, container: container,
            ownerTree: ownerTree)
    }

    var session: SessionID { F.session }
    var sessionSubject: LaneSubject { .session(sessionID: F.session) }

    /// An offer whose workspace is the session's lane checkout.
    func offer(_ leaseID: UUID = UUID()) -> WorkspaceLeaseOffer {
        F.offer(leaseID, spec: WorkspaceLeaseSpec(
            workspaceClass: .linuxVM, architectures: ["arm64"], logicalName: "session-vm",
            worktree: WorkspaceLeaseWorktree(
                sessionID: F.session, projectUUID: Self.projectUUID, guestPath: ownerTree)))
    }

    /// One lane pass on each side, then let in-flight frames land.
    func tick() async {
        await grantorLanes.tick()
        await ownerLanes.tick()
        await settle()
    }

    /// Advance virtual time by `seconds` (lease and lane timers fire), then tick.
    func advance(_ seconds: Double) async {
        clock.advance(by: .milliseconds(Int64(seconds * 1000)))
        await tick()
    }

    /// Frames stop moving: the lane position of both sides is unchanged across a few samples.
    func settle() async {
        var stable = 0
        var last: [UInt64?] = []
        var spins = 0
        while stable < 4, spins < 300 {
            spins += 1
            try? await Task.sleep(for: .milliseconds(5))
            let sample: [UInt64?] = [
                await grantorLanes.replica(sessionSubject)?.cursor?.opSeq,
                await ownerLanes.servedCursor(sessionSubject)?.opSeq,
                UInt64(await link.framesDelivered),
            ]
            if sample == last { stable += 1 } else { stable = 0 }
            last = sample
        }
    }

    /// Ticks (advancing virtual time a little each) until `condition` holds.
    func drive(
        _ seconds: Double = 0.5, upTo rounds: Int = 40, until condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<rounds {
            if await condition() { return true }
            await advance(seconds)
        }
        return await condition()
    }

    /// The grantor's checkout of the session lane (what its guest mounts).
    func grantorTree() async -> URL? { await grantorLanes.leaseCheckoutTree(session) }

    func ownerWrite(_ path: String, _ text: String) throws {
        let url = URL(fileURLWithPath: ownerTree).appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func ownerRead(_ path: String) -> String? {
        FileManager.default.contents(atPath: (ownerTree as NSString).appendingPathComponent(path))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// What the guest writes into its mount.
    func guestWrite(_ path: String, _ text: String) async throws {
        guard let tree = await grantorTree() else { throw LeaseTestFailure("no lease checkout") }
        let url = tree.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func guestRead(_ path: String) async -> String? {
        guard let tree = await grantorTree() else { return nil }
        return FileManager.default.contents(atPath: tree.appendingPathComponent(path).path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func stop() async {
        await ownerLanes.stop()
        await grantorLanes.stop()
        await borrower.stop()
        await lease.stop()
        try? FileManager.default.removeItem(atPath: container)
    }
}
