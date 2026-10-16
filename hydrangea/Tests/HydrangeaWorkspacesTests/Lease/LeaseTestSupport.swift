import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// Shared values for the C5 lease model tests: a virtual clock and minimal leases.
enum LeaseFixtures {
    static let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    static let session = SessionID(rawValue: "5E55-0000-4000-8000-00000000C5C5")
    static let otherSession = SessionID(rawValue: "5E55-0000-4000-8000-00000000C5C6")
    static let grantor = "grantor"
    static let borrower = "borrower"
    static let epoch = "boot-1"

    static func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!
    }

    static func spec(
        _ workspaceClass: WorkspaceClass = .linuxVM, name: String = "session-vm"
    ) -> WorkspaceLeaseSpec {
        WorkspaceLeaseSpec(workspaceClass: workspaceClass, architectures: ["arm64"], logicalName: name)
    }

    static func offer(
        _ leaseID: UUID, session: SessionID = session, generation: UInt64? = 1,
        spec: WorkspaceLeaseSpec = spec(), adopt: UUID? = nil
    ) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: leaseID, sessionID: session, ownerGeneration: generation, spec: spec,
            adopt: adopt.map(WorkspaceLeaseAdoption.init(priorLeaseID:)))
    }

    /// The provider's hold for an offer: a fresh id, as a real provider would mint.
    static func localHold(
        for offer: WorkspaceLeaseOffer, generation: UInt64 = 1, physicalName: String = "vm-7f3a"
    ) -> WorkspaceLease {
        WorkspaceLease(
            workspace: WorkspaceID(
                name: offer.spec.logicalName,
                workspaceClass: offer.spec.requestedClass ?? .linuxVM),
            physicalName: physicalName, generation: generation, owner: offer.sessionID,
            ownerGeneration: offer.ownerGeneration, kind: .run, acquiredAt: t0)
    }

    static func exec(
        _ leaseID: UUID, _ execID: UUID, laneOpSeq: UInt64? = nil
    ) -> LeaseExecRequest {
        LeaseExecRequest(
            leaseID: leaseID, execID: execID, argv: ["make"], workdir: "/work", laneOpSeq: laneOpSeq)
    }

    /// A grantor table with one granted lease.
    static func grantorWithLease(
        _ leaseID: UUID = id(1), generation: UInt64? = 1,
        configuration: WorkspaceLeaseConfiguration = .default
    ) -> (WorkspaceLeaseGrantorTable, WorkspaceLeaseGrant) {
        var table = WorkspaceLeaseGrantorTable(
            grantorDeviceID: grantor, grantorEpoch: epoch, configuration: configuration)
        let offer = offer(leaseID, generation: generation)
        _ = table.admit(offer, from: borrower, now: t0)
        let (grant, _) = table.record(
            offer, from: borrower, local: localHold(for: offer), architecture: "arm64", now: t0)
        return (table, grant)
    }
}
