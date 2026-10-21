import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

// What a viewer shows of this node's leases (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.20): the
// leases it holds as a borrower, and the ones it serves as a grantor, each with who lends to whom,
// what kind of workspace it is, where it stands, and how many guest writes the owner has parked.
// Read-only and built from state the two roles already keep; it starts nothing.

/// One lease as a viewer row.
public struct HydrangeaLeaseRow: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable, Equatable {
        /// This node borrows the workspace for one of its sessions.
        case held
        /// This node lends the workspace to another device.
        case served
    }

    /// Where the lease stands.
    public enum State: String, Sendable, Equatable {
        case active
        /// Fenced by a newer owner generation: the guest stays warm for the new owner to adopt.
        case warmForAdoption
    }

    public var id: UUID { leaseID }
    public let leaseID: UUID
    public let role: Role
    public let grantorDeviceID: String
    public let borrowerDeviceID: String
    public let sessionID: SessionID
    /// The workspace class raw value; nil for a served lease this build lists from its lane
    /// bookkeeping alone (a worktree lease), which does not name the class.
    public let workspaceClass: String?
    /// The lease kind raw value (`run`, `pin`) when the node knows it.
    public let kind: String?
    public let architecture: String?
    public let state: State
    public let grantedAt: Date?
    /// Guest writes of this lease the owner kept its own edit over and set aside (Parked Edits).
    public let parkedCount: Int

    public init(
        leaseID: UUID, role: Role, grantorDeviceID: String, borrowerDeviceID: String,
        sessionID: SessionID, workspaceClass: String? = nil, kind: String? = nil,
        architecture: String? = nil, state: State = .active, grantedAt: Date? = nil,
        parkedCount: Int = 0
    ) {
        self.leaseID = leaseID
        self.role = role
        self.grantorDeviceID = grantorDeviceID
        self.borrowerDeviceID = borrowerDeviceID
        self.sessionID = sessionID
        self.workspaceClass = workspaceClass
        self.kind = kind
        self.architecture = architecture
        self.state = state
        self.grantedAt = grantedAt
        self.parkedCount = parkedCount
    }
}

public struct HydrangeaLeaseDiagnostics: Sendable, Equatable {
    /// Leases this node borrows, oldest grant first.
    public var held: [HydrangeaLeaseRow]
    /// Leases this node lends, by lease id.
    public var served: [HydrangeaLeaseRow]
    /// Offers this node has sent and not had answered.
    public var pendingOffers: Int

    public init(held: [HydrangeaLeaseRow] = [], served: [HydrangeaLeaseRow] = [], pendingOffers: Int = 0) {
        self.held = held
        self.served = served
        self.pendingOffers = pendingOffers
    }

    public var isEmpty: Bool { held.isEmpty && served.isEmpty && pendingOffers == 0 }
}

extension HydrangeaNode {
    /// The node's leases for a viewer: held (borrowed) and served (lent). Empty before either role
    /// has started. A served lease without a lane checkout (no worktree) is not listed: the grantor
    /// keeps no readable record of it outside its private table (a follow-up for its owner).
    public func leaseDiagnostics() async -> HydrangeaLeaseDiagnostics {
        // An immutable, Sendable snapshot: the grantor's closures below run across isolation.
        var counts: [UUID: Int] = [:]
        if let service = laneService {
            for record in await service.leaseParkedEdits() {
                counts[record.provenance.leaseID, default: 0] += 1
            }
        }
        let parked = counts
        var diagnostics = HydrangeaLeaseDiagnostics()
        if let borrower = leaseBorrower {
            diagnostics.pendingOffers = await borrower.pendingOfferCount()
            diagnostics.held = await borrower.heldLeases().sorted { $0.grantedAt < $1.grantedAt }
                .map { lease in
                    HydrangeaLeaseRow(
                        leaseID: lease.id, role: .held, grantorDeviceID: lease.grantorDeviceID,
                        borrowerDeviceID: lease.borrowerDeviceID, sessionID: lease.local.owner,
                        workspaceClass: lease.local.workspace.workspaceClass.rawValue,
                        kind: lease.local.kind.rawValue, architecture: lease.architecture,
                        grantedAt: lease.grantedAt, parkedCount: parked[lease.id] ?? 0)
                }
        }
        if let grantor = leaseGrantor {
            let device = serverDependencies.ownerDeviceIDProvider.value() ?? ""
            func row(_ grant: HydrangeaLeaseLaneGrant, _ state: HydrangeaLeaseRow.State) -> HydrangeaLeaseRow {
                HydrangeaLeaseRow(
                    leaseID: grant.leaseID, role: .served, grantorDeviceID: device,
                    borrowerDeviceID: grant.borrowerDeviceID, sessionID: grant.sessionID,
                    state: state, parkedCount: parked[grant.leaseID] ?? 0)
            }
            diagnostics.served =
                await grantor.laneGrants().map { row($0, .active) }
                + grantor.warmLaneGrants().map { row($0, .warmForAdoption) }
        }
        return diagnostics
    }
}
