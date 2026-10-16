import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("C5 mesh workspace lease: the wire form of a local lease")
struct MeshWorkspaceLeaseTests {
    private let local = WorkspaceLease(
        id: LeaseFixtures.id(1),
        workspace: WorkspaceID(name: "session-vm", workspaceClass: .macOSVM),
        physicalName: "session-vm-7f3a", generation: 3, owner: LeaseFixtures.session,
        ownerGeneration: 2, kind: .pin, acquiredAt: LeaseFixtures.t0)

    @Test("the hold encodes key for key as the local lease does")
    func holdIsTheLocalLeaseEncoding() throws {
        #expect(try ProtocolJSON.encode(local.hold) == ProtocolJSON.encode(local))
        let unfenced = WorkspaceLease(
            workspace: WorkspaceID(name: "c", workspaceClass: .scratchContainer), physicalName: "c",
            generation: 1, owner: LeaseFixtures.session, ownerGeneration: nil,
            acquiredAt: LeaseFixtures.t0)
        #expect(try ProtocolJSON.encode(unfenced.hold) == ProtocolJSON.encode(unfenced))
        #expect(try WorkspaceLease(hold: local.hold) == local)
    }

    @Test("a grant round-trips into the same mesh lease, its id being the local id")
    func grantRoundTrip() throws {
        let lease = MeshWorkspaceLease(
            local: local, grantorDeviceID: "g", borrowerDeviceID: "b", grantorEpoch: "boot-1",
            architecture: "x86_64", emulated: true, guestWorktreePath: "/Users/dev/wt",
            grantedAt: LeaseFixtures.t0)
        #expect(lease.id == local.id)
        #expect(lease.grant.leaseID == local.id)
        #expect(try MeshWorkspaceLease(grant: lease.grant) == lease)
        let event = WorkspaceLeaseEvent.grant(lease.grant)
        guard case .grant(let decoded) = try WorkspaceLeaseEvent(body: event.body()) else {
            Issue.record("not a grant")
            return
        }
        #expect(try MeshWorkspaceLease(grant: decoded) == lease)
    }

    @Test("an unknown class or kind is refused, not guessed")
    func unknownValuesThrow() {
        var hold = local.hold
        hold = WorkspaceLeaseHold(
            id: hold.id, workspace: .init(name: "x", workspaceClass: "androidVM"),
            physicalName: hold.physicalName, generation: hold.generation, owner: hold.owner,
            ownerGeneration: hold.ownerGeneration, kind: hold.kind, acquiredAt: hold.acquiredAt)
        #expect(throws: WorkspaceLeaseWireError.unknownClass("androidVM")) {
            try WorkspaceLease(hold: hold)
        }
        let badKind = WorkspaceLeaseHold(
            id: local.id, workspace: .init(name: "x", workspaceClass: "linuxVM"),
            physicalName: "x", generation: 1, owner: LeaseFixtures.session, ownerGeneration: nil,
            kind: "borrow", acquiredAt: LeaseFixtures.t0)
        #expect(throws: WorkspaceLeaseWireError.unknownKind("borrow")) {
            try WorkspaceLease(hold: badKind)
        }
    }

    @Test("every guest class is leasable and the host is not")
    func leasableClasses() {
        for workspaceClass in WorkspaceClass.allCases {
            #expect(workspaceClass.isLeasable == (workspaceClass != .host))
        }
        #expect(!LeaseFixtures.spec(.host).isLeasable)
        #expect(LeaseFixtures.spec(.scratchContainer).isLeasable)
        let unknown = WorkspaceLeaseSpec(
            workspaceClass: "androidVM", architectures: [], logicalName: "x")
        #expect(unknown.requestedClass == nil)
        #expect(!unknown.isLeasable)
    }

    @Test("the typed spec initializer writes the class raw value and the user")
    func typedSpec() {
        let spec = WorkspaceLeaseSpec(
            workspaceClass: .sessionContainer, architectures: ["arm64"], logicalName: "c",
            guestUser: WorkspaceUser(uid: 501, gid: 20))
        #expect(spec.workspaceClass == "sessionContainer")
        #expect(spec.requestedClass == .sessionContainer)
        #expect(spec.workspaceUser == WorkspaceUser(uid: 501, gid: 20))
    }

    @Test("the timers default to the C5 decision-13 values")
    func defaultTimers() {
        let configuration = WorkspaceLeaseConfiguration.default
        #expect(configuration.heartbeatInterval == 5)
        #expect(configuration.orphanAfter == 15)
        #expect(configuration.orphanGrace == 120)
        #expect(configuration.adoptionGrace == 120)
        #expect(configuration.grantorSilence == 15)
        #expect(configuration.execBarrier == 5)
        #expect(configuration.writeBackWait == 30)
        #expect(configuration.outputRingBytes == 8 * 1024 * 1024)
    }
}
