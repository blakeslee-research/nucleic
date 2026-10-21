import Foundation
import HydrangeaProtocol

// Cross-host workspace leases (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.3): a remote lease is
// the grantor's local `WorkspaceLease`, taken verbatim, plus where it lives. The wire payloads are in
// HydrangeaProtocol/Workspace; this file is the typed side of them.

/// A granted cross-host lease. `local.id` is the lease id on every host, so
/// `PreparedWorkspace.leaseID` and `WorkspaceRunAttachment.leaseID` name a remote lease with no new
/// field. The borrower never constructs `local` itself: `owner`, `ownerGeneration`, `generation` and
/// `physicalName` mean what they mean on the grantor.
public struct MeshWorkspaceLease: Sendable, Hashable, Codable {
    public let local: WorkspaceLease
    public let grantorDeviceID: String
    public let borrowerDeviceID: String
    /// The grantor node's boot instance. A restart ends every lease it granted.
    public let grantorEpoch: String
    /// What the guest runs at (`arm64`, `x86_64`).
    public let architecture: String
    public let emulated: Bool
    /// The owner's absolute worktree path as the guest mounts it.
    public let guestWorktreePath: String?
    public let grantedAt: Date

    public var id: UUID { local.id }

    public init(
        local: WorkspaceLease, grantorDeviceID: String, borrowerDeviceID: String,
        grantorEpoch: String, architecture: String, emulated: Bool = false,
        guestWorktreePath: String? = nil, grantedAt: Date
    ) {
        self.local = local
        self.grantorDeviceID = grantorDeviceID
        self.borrowerDeviceID = borrowerDeviceID
        self.grantorEpoch = grantorEpoch
        self.architecture = architecture
        self.emulated = emulated
        self.guestWorktreePath = guestWorktreePath
        self.grantedAt = grantedAt
    }

    /// Read a grant off the wire.
    ///
    /// - Throws: ``WorkspaceLeaseWireError`` for a class or lease kind this build does not know.
    public init(grant: WorkspaceLeaseGrant) throws {
        self.init(
            local: try WorkspaceLease(hold: grant.hold), grantorDeviceID: grant.grantorDeviceID,
            borrowerDeviceID: grant.borrowerDeviceID, grantorEpoch: grant.grantorEpoch,
            architecture: grant.architecture, emulated: grant.emulated,
            guestWorktreePath: grant.guestWorktreePath, grantedAt: grant.grantedAt)
    }

    /// The grant to send.
    public var grant: WorkspaceLeaseGrant {
        WorkspaceLeaseGrant(
            hold: local.hold, grantorDeviceID: grantorDeviceID, borrowerDeviceID: borrowerDeviceID,
            grantorEpoch: grantorEpoch, architecture: architecture, emulated: emulated,
            guestWorktreePath: guestWorktreePath, grantedAt: grantedAt)
    }
}

/// A lease payload this build cannot represent.
public enum WorkspaceLeaseWireError: Error, Equatable, CustomStringConvertible {
    /// A workspace class raw value this build does not know.
    case unknownClass(String)
    /// A lease kind raw value this build does not know.
    case unknownKind(String)

    public var description: String {
        switch self {
        case .unknownClass(let raw): return "unknown workspace class \(raw)"
        case .unknownKind(let raw): return "unknown lease kind \(raw)"
        }
    }
}

extension WorkspaceLease {
    /// The wire form, key for key the same as this type's own `Codable` encoding.
    public var hold: WorkspaceLeaseHold {
        WorkspaceLeaseHold(
            id: id,
            workspace: .init(name: workspace.name, workspaceClass: workspace.workspaceClass.rawValue),
            physicalName: physicalName, generation: generation, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind.rawValue, acquiredAt: acquiredAt)
    }

    /// Read a grantor's hold.
    ///
    /// - Throws: ``WorkspaceLeaseWireError`` for a class or lease kind this build does not know.
    public init(hold: WorkspaceLeaseHold) throws {
        guard let workspaceClass = WorkspaceClass(rawValue: hold.workspace.workspaceClass) else {
            throw WorkspaceLeaseWireError.unknownClass(hold.workspace.workspaceClass)
        }
        guard let kind = Kind(rawValue: hold.kind) else {
            throw WorkspaceLeaseWireError.unknownKind(hold.kind)
        }
        self.init(
            id: hold.id, workspace: WorkspaceID(name: hold.workspace.name, workspaceClass: workspaceClass),
            physicalName: hold.physicalName, generation: hold.generation, owner: hold.owner,
            ownerGeneration: hold.ownerGeneration, kind: kind, acquiredAt: hold.acquiredAt)
    }
}

extension WorkspaceLeaseSpec {
    /// A request for a class this build names.
    public init(
        workspaceClass: WorkspaceClass, architectures: [String], allowsEmulation: Bool = false,
        logicalName: String, image: String? = nil, cpus: Int? = nil, memoryGiB: Int? = nil,
        diskGiB: Int? = nil, workdir: String? = nil, env: [String: String] = [:],
        guestUser: WorkspaceUser? = nil, worktree: WorkspaceLeaseWorktree? = nil
    ) {
        self.init(
            workspaceClass: workspaceClass.rawValue, architectures: architectures,
            allowsEmulation: allowsEmulation, logicalName: logicalName, image: image, cpus: cpus,
            memoryGiB: memoryGiB, diskGiB: diskGiB, workdir: workdir, env: env,
            guestUser: guestUser.map { WorkspaceLeaseUser(uid: $0.uid, gid: $0.gid) },
            worktree: worktree)
    }

    /// The requested class, when this build knows it.
    public var requestedClass: WorkspaceClass? { WorkspaceClass(rawValue: workspaceClass) }

    /// Whether the request may be leased at all: a known guest class (C5 decision 10 keeps `host`
    /// out, because lending a host shell is remote code execution with no workspace boundary).
    public var isLeasable: Bool { requestedClass?.isLeasable ?? false }

    /// The guest user, typed.
    public var workspaceUser: WorkspaceUser? { guestUser.map { WorkspaceUser(uid: $0.uid, gid: $0.gid) } }
}

extension WorkspaceClass {
    /// Whether another member may borrow a workspace of this class (C5 decision 10): every guest
    /// class, and never the host itself.
    public var isLeasable: Bool { self != .host }
}

/// The lease timers and bounds (C5 decision 13). Drills run them on the node clock; every value is
/// a plain number so a host or a test may shorten them.
public struct WorkspaceLeaseConfiguration: Sendable, Equatable {
    /// How often the grantor sends a heartbeat on an otherwise idle channel, and how often the
    /// borrower acknowledges.
    public var heartbeatInterval: TimeInterval
    /// Borrower silence after which the grantor marks its leases orphaned. Running commands go on.
    public var orphanAfter: TimeInterval
    /// How long an orphaned lease waits for the borrower to resume before it is reaped.
    public var orphanGrace: TimeInterval
    /// How long a fenced lease's guest stays warm for the new owner to adopt (C5 decision 6).
    public var adoptionGrace: TimeInterval
    /// Grantor silence after which the borrower suspects it and probes its presence.
    public var grantorSilence: TimeInterval
    /// How long a command waits for the grantor's lane checkout to reach the owner's cursor before
    /// it runs anyway.
    public var execBarrier: TimeInterval
    /// How long the owner holds a command's exit for its write-back before reporting it pending.
    public var writeBackWait: TimeInterval
    /// Output buffered per command before the grantor stops reading the command's pipes.
    public var outputRingBytes: Int
    /// How long a silent grantor stays suspected while its relay presence probe does not report
    /// it absent (present, or the relay unreachable), before the borrower gives its leases up
    /// anyway. The grantor reaps an unacknowledged lease `orphanAfter + orphanGrace` after the
    /// borrower last reached it, which the default matches (C5 P4).
    public var grantorSuspectGrace: TimeInterval
    /// The borrower coalesces output acknowledgements: one `ack` per this interval, or sooner once
    /// `ackBatchBytes` of new output arrived, whichever comes first. The empty keepalive every
    /// `heartbeatInterval` is unchanged.
    public var ackBatchInterval: TimeInterval
    /// New output bytes that force an acknowledgement before `ackBatchInterval` ends.
    public var ackBatchBytes: Int

    public init(
        heartbeatInterval: TimeInterval = 5, orphanAfter: TimeInterval = 15,
        orphanGrace: TimeInterval = 120, adoptionGrace: TimeInterval = 120,
        grantorSilence: TimeInterval = 15, execBarrier: TimeInterval = 5,
        writeBackWait: TimeInterval = 30, outputRingBytes: Int = 8 * 1024 * 1024,
        grantorSuspectGrace: TimeInterval = 120, ackBatchInterval: TimeInterval = 0.05,
        ackBatchBytes: Int = 64 * 1024
    ) {
        self.heartbeatInterval = max(0, heartbeatInterval)
        self.orphanAfter = max(0, orphanAfter)
        self.orphanGrace = max(0, orphanGrace)
        self.adoptionGrace = max(0, adoptionGrace)
        self.grantorSilence = max(0, grantorSilence)
        self.execBarrier = max(0, execBarrier)
        self.writeBackWait = max(0, writeBackWait)
        self.outputRingBytes = max(1, outputRingBytes)
        self.grantorSuspectGrace = max(0, grantorSuspectGrace)
        self.ackBatchInterval = max(0, ackBatchInterval)
        self.ackBatchBytes = max(1, ackBatchBytes)
    }

    public static let `default` = WorkspaceLeaseConfiguration()
}
