import Foundation
import HydrangeaProtocol

/// Why the borrower lost a lease.
public enum WorkspaceLeaseLoss: Sendable, Hashable {
    /// The grantor ended it (its `revoke` event).
    case revoked(WorkspaceLeaseEndReason)
    /// The grantor's epoch changed: it restarted, and every lease it granted before is gone.
    case grantorRestarted
    /// The grantor was silent past `grantorSilence` and either its relay presence probe reported it
    /// absent, or the probe did not and `grantorSuspectGrace` ran out.
    case grantorUnreachable
    /// The grantor's heartbeat no longer lists the lease (a revoke was missed across a gap).
    case forgotten
}

/// The borrower's leases as a pure state machine (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.4,
/// §1.6, §3.5). The node's borrower client (C5 P4) feeds it the grantor's events and the clock, and
/// performs what it returns: hand a grant to the waiting acquisition, fire `onLost` and fail
/// in-flight commands, probe a silent grantor's presence, deliver a command's exit once its
/// write-back landed.
public struct WorkspaceLeaseBorrowerTable: Sendable {
    public struct Held: Sendable, Equatable {
        public let lease: MeshWorkspaceLease
        public internal(set) var running: Set<UUID>
        /// The write-back lane op the owner has applied for this lease (C5 P5 feeds it).
        public internal(set) var appliedWriteBackOpSeq: UInt64
    }

    public struct Pending: Sendable, Equatable {
        public let offer: WorkspaceLeaseOffer
        public let grantorDeviceID: String
        public let offeredAt: Date
    }

    public enum Effect: Sendable, Equatable {
        case granted(MeshWorkspaceLease)
        /// The offer was refused: try the next candidate.
        case refused(leaseID: UUID, grantorDeviceID: String, reason: WorkspaceLeaseRefusal)
        /// The lease is gone: fire its attachment's `onLost`, and fail `inFlight` with a lost lease.
        case lost(MeshWorkspaceLease, WorkspaceLeaseLoss, inFlight: [UUID])
        /// An output frame for a command this borrower runs.
        case output(LeaseExecOutputHeader)
        /// A command's exit, ready for the tool (its write-back landed, or the wait ran out and
        /// `writeBackPending` is set).
        case exit(LeaseExecExit)
        /// Trace events for the owner's own trace, already checked against the lease's generation.
        case trace(LeaseTraceBatch)
        /// The grantor has been silent past `grantorSilence`: probe its presence, then call
        /// ``heard(from:now:)`` or ``confirmLost(grantor:now:)``.
        case suspect(grantorDeviceID: String)
    }

    private struct HeldExit: Sendable, Equatable {
        let exit: LeaseExecExit
        let opSeq: UInt64
        let deadline: Date
    }

    public let borrowerDeviceID: String
    public var configuration: WorkspaceLeaseConfiguration
    public private(set) var held: [UUID: Held] = [:]
    public private(set) var pending: [UUID: Pending] = [:]
    /// The epoch each grantor's channel last named.
    public private(set) var grantorEpochs: [String: String] = [:]
    private var lastHeard: [String: Date] = [:]
    /// A grantor silent past `grantorSilence`: since when, and when the last probe was asked.
    private struct Suspicion: Sendable, Equatable {
        let since: Date
        var lastProbe: Date
    }

    private var suspected: [String: Suspicion] = [:]
    private var heldExits: [HeldExit] = []
    /// Grantors whose heartbeats carry causal stamps (C5 P9), and the stamps heard per lease,
    /// ascending by forward position and bounded.
    private var stampingGrantors: Set<String> = []
    private var stamps: [UUID: [LeaseWriteBackCausal]] = [:]
    private static let stampLimit = 64

    /// Commands waiting for their write-back fence, for runtime diagnostics.
    public var heldExitCount: Int { heldExits.count }

    public init(borrowerDeviceID: String, configuration: WorkspaceLeaseConfiguration = .default) {
        self.borrowerDeviceID = borrowerDeviceID
        self.configuration = configuration
    }

    /// Live leases granted by `grantor`.
    public func leases(from grantor: String) -> [MeshWorkspaceLease] {
        held.values.map(\.lease).filter { $0.grantorDeviceID == grantor }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// The devices granting this session's live leases: the `SessionSummary.leaseGrantorIDs` stamp.
    public func grantorIDs(for session: SessionID) -> [String] {
        Array(Set(held.values.filter { $0.lease.local.owner == session }
            .map(\.lease.grantorDeviceID))).sorted()
    }

    /// Record an offer sent to `grantor`. Re-sending the same offer is idempotent on both sides.
    public mutating func offered(_ offer: WorkspaceLeaseOffer, to grantor: String, now: Date) {
        pending[offer.leaseID] = Pending(offer: offer, grantorDeviceID: grantor, offeredAt: now)
        if lastHeard[grantor] == nil { lastHeard[grantor] = now }
    }

    /// A command sent on a lease. False when the lease is not held (lost or never granted).
    public mutating func execSent(_ request: LeaseExecRequest) -> Bool {
        guard held[request.leaseID] != nil else { return false }
        held[request.leaseID]?.running.insert(request.execID)
        return true
    }

    /// The borrower released a lease; returns the input to send, nil when it was not held.
    public mutating func release(_ leaseID: UUID) -> WorkspaceLeaseInput? {
        pending[leaseID] = nil
        stamps[leaseID] = nil
        guard held.removeValue(forKey: leaseID) != nil else { return nil }
        heldExits.removeAll { $0.exit.leaseID == leaseID }
        return .release(WorkspaceLeaseRelease(leaseID: leaseID))
    }

    /// The channel to `grantor` (re)opened on `epoch`, the frame epoch it carries. A different
    /// epoch than before means the grantor restarted: every lease it granted is lost.
    public mutating func channelEpoch(_ epoch: String, from grantor: String, now: Date) -> [Effect] {
        heard(from: grantor, now: now)
        defer { grantorEpochs[grantor] = epoch }
        guard let known = grantorEpochs[grantor], known != epoch else { return [] }
        return loseAll(from: grantor, .grantorRestarted)
    }

    /// One event from `grantor`.
    public mutating func receive(
        _ event: WorkspaceLeaseEvent, from grantor: String, now: Date
    ) -> [Effect] {
        heard(from: grantor, now: now)
        switch event {
        case .grant(let grant):
            guard let offer = pending[grant.leaseID], offer.grantorDeviceID == grant.grantorDeviceID,
                grant.grantorDeviceID == grantor, grant.borrowerDeviceID == borrowerDeviceID,
                let lease = try? MeshWorkspaceLease(grant: grant)
            else {
                // A re-grant of a lease already held is the answer to a re-sent offer.
                return []
            }
            var effects = channelEpoch(grant.grantorEpoch, from: grantor, now: now)
            pending[grant.leaseID] = nil
            held[lease.id] = Held(lease: lease, running: [], appliedWriteBackOpSeq: 0)
            effects.append(.granted(lease))
            return effects
        case .refused(let refused):
            guard let offer = pending.removeValue(forKey: refused.leaseID) else { return [] }
            return [.refused(
                leaseID: refused.leaseID, grantorDeviceID: offer.grantorDeviceID,
                reason: refused.reason)]
        case .revoked(let end):
            pending[end.leaseID] = nil
            return lose(end.leaseID, .revoked(end.reason))
        case .heartbeat(let heartbeat):
            var effects = channelEpoch(heartbeat.grantorEpoch, from: grantor, now: now)
            let listed = Set(heartbeat.leaseIDs)
            for lease in leases(from: grantor) where !listed.contains(lease.id) {
                effects += lose(lease.id, .forgotten)
            }
            if let causal = heartbeat.writeBackCausal {
                stampingGrantors.insert(grantor)
                noteStamps(causal, from: grantor)
            }
            return effects
        case .output(let header):
            guard let lease = held[header.leaseID], lease.running.contains(header.execID) else {
                return []
            }
            return [.output(header)]
        case .exit(let exit):
            guard var lease = held[exit.leaseID], lease.running.remove(exit.execID) != nil else {
                return []
            }
            held[exit.leaseID] = lease
            if let opSeq = exit.writeBackOpSeq, lease.appliedWriteBackOpSeq < opSeq {
                heldExits.append(HeldExit(
                    exit: exit, opSeq: opSeq, deadline: now.addingTimeInterval(configuration.writeBackWait)))
                return []
            }
            return [.exit(exit)]
        case .trace(let batch):
            guard let lease = held[batch.leaseID],
                batch.ownerGeneration == lease.lease.local.ownerGeneration
            else { return [] }
            return [.trace(batch)]
        case .unknown:
            return []
        }
    }

    /// The leases a grantor's heartbeat lists that this borrower neither holds nor waits on (C5
    /// P9): leases of a previous process of this device, which restarted and no longer knows them.
    /// The grantor renews every lease of a device on any input from it, so the new process's own
    /// keepalives would hold them alive forever; the caller releases each.
    public func unheld(_ leaseIDs: [UUID]) -> [UUID] {
        leaseIDs.filter { held[$0] == nil && pending[$0] == nil }
    }

    /// Whether the lease's grantor stamps its write-back lane causally (C5 P9). When it does, the
    /// owner trusts a forward ack to mean "the guest's earlier writes are in" only through
    /// ``causalCoverage(leaseID:forward:)``; when it does not, the older ack rule stands.
    public func isCausallyStamped(_ leaseID: UUID) -> Bool {
        held[leaseID].map { stampingGrantors.contains($0.lease.grantorDeviceID) } ?? false
    }

    /// The write-back position the owner must have applied before its own edit, published as the
    /// session-lane op `forward.opSeq` in `forward.epoch`, may be treated as seen by the guest: the
    /// stamp of the first forward position at or past it. Nil while no such stamp has arrived (the
    /// ack outran it, or no later forward frame has been applied yet).
    public func causalCoverage(leaseID: UUID, forward: LaneCursor) -> LaneCursor? {
        stamps[leaseID]?.first {
            $0.forward.epoch == forward.epoch && $0.forward.opSeq >= forward.opSeq
        }?.writeBack
    }

    /// Any frame from `grantor` renews it; a suspected grantor that speaks again is cleared.
    public mutating func heard(from grantor: String, now: Date) {
        lastHeard[grantor] = now
        suspected[grantor] = nil
    }

    /// How often a suspected grantor's presence is asked again: one silence window, at least 1 s.
    private var reprobeInterval: TimeInterval { max(1, configuration.grantorSilence) }

    /// Grantors suspected now, sorted.
    public var suspectedGrantors: [String] { suspected.keys.sorted() }

    /// The relay presence probe reported a suspected grantor gone: its leases are lost. A probe
    /// that did not (the relay still sees the grantor, or cannot be asked) leaves it suspected:
    /// ``tick(now:)`` asks again every silence window and gives up at `grantorSuspectGrace`.
    public mutating func confirmLost(grantor: String, now: Date) -> [Effect] {
        suspected[grantor] = nil
        lastHeard[grantor] = nil
        for (id, offer) in pending where offer.grantorDeviceID == grantor { pending[id] = nil }
        return loseAll(from: grantor, .grantorUnreachable)
    }

    /// The owner applied the lease's write-back lane through `opSeq`: exits waiting for it are
    /// ready.
    public mutating func writeBackApplied(
        leaseID: UUID, through opSeq: UInt64, now: Date
    ) -> [Effect] {
        guard var lease = held[leaseID] else { return [] }
        lease.appliedWriteBackOpSeq = max(lease.appliedWriteBackOpSeq, opSeq)
        held[leaseID] = lease
        var ready: [Effect] = []
        heldExits.removeAll { waiter in
            guard waiter.exit.leaseID == leaseID, waiter.opSeq <= opSeq else { return false }
            ready.append(.exit(waiter.exit))
            return true
        }
        return ready
    }

    /// Advance the clock: exits whose write-back did not land in time are delivered as pending;
    /// grantors silent past `grantorSilence` are suspected and probed, probed again every silence
    /// window while they stay silent, and lost once suspected for `grantorSuspectGrace`.
    public mutating func tick(now: Date) -> [Effect] {
        var effects: [Effect] = []
        heldExits.removeAll { waiter in
            guard waiter.deadline <= now else { return false }
            let exit = waiter.exit
            effects.append(.exit(LeaseExecExit(
                leaseID: exit.leaseID, execID: exit.execID, exitCode: exit.exitCode,
                signal: exit.signal, stdoutLength: exit.stdoutLength,
                stderrLength: exit.stderrLength, writeBackOpSeq: exit.writeBackOpSeq,
                writeBackPending: true, parkedPaths: exit.parkedPaths, failure: exit.failure)))
            return true
        }
        let grantors = Set(held.values.map(\.lease.grantorDeviceID))
            .union(pending.values.map(\.grantorDeviceID))
        for grantor in grantors.sorted() {
            if var suspicion = suspected[grantor] {
                if now.timeIntervalSince(suspicion.since) >= configuration.grantorSuspectGrace {
                    effects += giveUp(on: grantor)
                } else if now.timeIntervalSince(suspicion.lastProbe) >= reprobeInterval {
                    suspicion.lastProbe = now
                    suspected[grantor] = suspicion
                    effects.append(.suspect(grantorDeviceID: grantor))
                }
                continue
            }
            guard let last = lastHeard[grantor],
                now.timeIntervalSince(last) >= configuration.grantorSilence
            else { continue }
            suspected[grantor] = Suspicion(since: now, lastProbe: now)
            effects.append(.suspect(grantorDeviceID: grantor))
        }
        return effects
    }

    /// The next time ``tick(now:)`` has something to do.
    public func nextDeadline() -> Date? {
        var deadlines = heldExits.map(\.deadline)
        let grantors = Set(held.values.map(\.lease.grantorDeviceID))
            .union(pending.values.map(\.grantorDeviceID))
        for grantor in grantors {
            if let suspicion = suspected[grantor] {
                deadlines.append(suspicion.since.addingTimeInterval(configuration.grantorSuspectGrace))
                deadlines.append(suspicion.lastProbe.addingTimeInterval(reprobeInterval))
            } else if let last = lastHeard[grantor] {
                deadlines.append(last.addingTimeInterval(configuration.grantorSilence))
            }
        }
        return deadlines.min()
    }

    /// The acknowledgement keepalive owed to a grantor's channel (positions come from the output
    /// assemblers the client keeps per command).
    public static func keepalive(_ positions: [LeaseOutputPosition] = []) -> WorkspaceLeaseInput {
        .ack(LeaseChannelAck(outputs: positions))
    }

    // MARK: - Private

    private mutating func noteStamps(_ causal: [LeaseWriteBackCausal], from grantor: String) {
        for stamp in causal {
            guard let lease = held[stamp.leaseID], lease.lease.grantorDeviceID == grantor else {
                continue
            }
            var list = stamps[stamp.leaseID] ?? []
            if let index = list.firstIndex(where: { $0.forward == stamp.forward }) {
                // The same forward position stamped again: the later reading is the stronger.
                if list[index].writeBack.epoch == stamp.writeBack.epoch,
                    list[index].writeBack.opSeq >= stamp.writeBack.opSeq
                { continue }
                list[index] = stamp
            } else {
                list.append(stamp)
                list.sort {
                    $0.forward.epoch != $1.forward.epoch
                        ? $0.forward.epoch < $1.forward.epoch : $0.forward.opSeq < $1.forward.opSeq
                }
                if list.count > Self.stampLimit { list.removeFirst(list.count - Self.stampLimit) }
            }
            stamps[stamp.leaseID] = list
        }
    }

    private mutating func lose(_ leaseID: UUID, _ loss: WorkspaceLeaseLoss) -> [Effect] {
        guard let lost = held.removeValue(forKey: leaseID) else { return [] }
        stamps[leaseID] = nil
        heldExits.removeAll { $0.exit.leaseID == leaseID }
        return [.lost(lost.lease, loss, inFlight: lost.running.sorted { $0.uuidString < $1.uuidString })]
    }

    /// The suspicion outlasted its grace: the grantor's leases and offers are given up.
    private mutating func giveUp(on grantor: String) -> [Effect] {
        suspected[grantor] = nil
        lastHeard[grantor] = nil
        for (id, offer) in pending where offer.grantorDeviceID == grantor { pending[id] = nil }
        return loseAll(from: grantor, .grantorUnreachable)
    }

    private mutating func loseAll(from grantor: String, _ loss: WorkspaceLeaseLoss) -> [Effect] {
        leases(from: grantor).flatMap { lose($0.id, loss) }
    }
}
