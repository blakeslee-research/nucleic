import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode

/// C5 P4: the owner's lane server authorizes the `.lease` role for the devices its own summary
/// stamps as lease grantors (`HydrangeaNode.leaseGrantorIDs`), besides the host's
/// `laneLeaseHolders` (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.7).
@Suite("Lease grantors follow the session lane as .lease", .serialized)
struct HydrangeaLeaseLaneRoleTests {
    private actor Sink {
        var frames: [LaneFrame] = []
        func take(_ frame: LaneFrame) -> Bool {
            frames.append(frame)
            return true
        }
    }

    private static let session = SessionID(rawValue: "lease-lane-chat")
    private static let subject = LaneSubject.session(sessionID: session)

    private struct Owner {
        let lanes: HydrangeaNodeLanes
        let delegate: LaneTestDelegate
        let stamps: HydrangeaLeaseGrantorStamps
        let container: String
    }

    private func makeOwner() async throws -> Owner {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lease-lanes-\(UUID().uuidString)")
        let worktree = (container as NSString).appendingPathComponent("worktree")
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        try await GitRunner().checked(["init", "-q", "-b", "nucleic/lease-chat"], in: worktree)
        try Data("# leased\n".utf8).write(to: URL(fileURLWithPath: worktree)
            .appendingPathComponent("README.md"))
        let delegate = LaneTestDelegate()
        delegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: Self.session, path: worktree, branch: "nucleic/lease-chat",
                projectUUID: LaneTestMesh.projectUUID, ownerGeneration: 1),
            for: Self.session)
        let stamps = HydrangeaLeaseGrantorStamps()
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        var environment = HydrangeaNodeLanesEnvironment(
            clock: clock.nodeClock, delegate: delegate,
            localDeviceID: { "owner-mac" },
            standbyDeviceID: { nil },
            laneKey: { _, _ in LaneTestMesh.key },
            root: URL(fileURLWithPath: (container as NSString).appendingPathComponent("convergence")),
            connectedPeerIDs: { [] },
            sendFollow: { _, _ in true },
            sendAck: { _, _ in true },
            installFrameHandler: { $0 ?? 1 },
            log: { _ in })
        environment.leaseGrantorIDs = { stamps.grantorIDs(for: $0) }
        return Owner(
            lanes: HydrangeaNodeLanes(environment: environment), delegate: delegate,
            stamps: stamps, container: container)
    }

    private func ask(
        _ owner: Owner, role: LaneFollowRole, peer: String
    ) async -> [LaneFrame] {
        let sink = Sink()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject, role: role, ownerGeneration: 1),
            from: SyncLanePeer(deviceID: peer, grantedScope: .control, isRelay: false),
            sink: { await sink.take($0) })
        try? await Task.sleep(for: .milliseconds(30))
        return await sink.frames
    }

    @Test("A stamped grantor is served the lane as .lease; no one else, and no other role")
    func stampedGrantorIsServed() async throws {
        let owner = try await makeOwner()
        defer { try? FileManager.default.removeItem(atPath: owner.container) }

        // Nothing is borrowed: no one holds a lease.
        #expect(await ask(owner, role: .lease, peer: "vm-host").first?.end?.reason == .notDesignated)

        // The borrower stamps the grantor (a lease was granted).
        owner.stamps.replace([Self.session: ["vm-host"]])
        let served = await ask(owner, role: .lease, peer: "vm-host")
        #expect(served.first?.end == nil)
        #expect(served.first?.reset != nil)
        // The grantor's stamp opens .lease only: not the standby role, not another device.
        #expect(await ask(owner, role: .standby, peer: "vm-host").first?.end?.reason == .notDesignated)
        #expect(await ask(owner, role: .follower, peer: "vm-host").first?.end?.reason == .notDesignated)
        #expect(await ask(owner, role: .lease, peer: "intruder").first?.end?.reason == .notDesignated)
        await owner.lanes.stop()
    }

    @Test("The host's own lease holders still count, and a released lease stops authorizing")
    func hostHoldersAndRelease() async throws {
        let owner = try await makeOwner()
        defer { try? FileManager.default.removeItem(atPath: owner.container) }

        owner.delegate.setLeaseHolders(["host-listed"], for: Self.session)
        #expect(await ask(owner, role: .lease, peer: "host-listed").first?.reset != nil)

        owner.stamps.replace([Self.session: ["vm-host"]])
        #expect(await ask(owner, role: .lease, peer: "vm-host").first?.reset != nil)
        // The lease ends: the stamp clears, and a new follow is refused again.
        owner.stamps.replace([:])
        #expect(await ask(owner, role: .lease, peer: "vm-host").first?.end?.reason == .notDesignated)
        // Another session's grantor is not this session's.
        owner.stamps.replace([SessionID(rawValue: "other-chat"): ["vm-host"]])
        #expect(await ask(owner, role: .lease, peer: "vm-host").first?.end?.reason == .notDesignated)
        await owner.lanes.stop()
    }
}
