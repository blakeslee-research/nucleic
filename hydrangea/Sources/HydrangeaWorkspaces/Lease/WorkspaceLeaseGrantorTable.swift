import Foundation
import HydrangeaProtocol

/// The grantor's leases as a pure state machine (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.4,
/// §1.6). Every transition takes the time it happens at, so drills drive it on a virtual clock; the
/// node's grantor service (C5 P3) owns the table, performs the effects it returns (acquire and
/// release local leases, kill commands, send events) and calls ``tick(now:)`` at
/// ``nextDeadline(after:)``.
///
/// Per lease: `active` (granted; the borrower is heard) → `orphaned` (borrower silent past
/// `orphanAfter`; commands keep running; a resume or any input makes it active again) → reaped
/// past `orphanGrace`. A newer owner generation for the session moves every older lease to `fenced`:
/// its commands are killed and its guest stays warm for `adoptionGrace`, for the new owner to adopt,
/// then it is reaped. Release and every revoke leave a tombstone, so a late re-offer or command for
/// an ended lease is answered, never re-granted.
public struct WorkspaceLeaseGrantorTable: Sendable {
    public enum State: Sendable, Equatable {
        case active
        case orphaned(since: Date)
        /// Fenced by `generation`; the guest stays warm for adoption until `at + adoptionGrace`.
        case fenced(at: Date, generation: UInt64)
    }

    public struct Entry: Sendable, Equatable {
        public let lease: MeshWorkspaceLease
        /// The hold exactly as the local provider returned it: what the grantor execs in and
        /// releases. `lease.local` is the same hold under the borrower-chosen lease id.
        public let localHold: WorkspaceLease
        public let sessionID: SessionID
        public internal(set) var state: State
        public internal(set) var lastHeardAt: Date
        /// Commands admitted and not yet finished.
        public internal(set) var running: Set<UUID>
        /// Every command id this lease has seen, so a re-sent request is recognized.
        public internal(set) var seen: Set<UUID>
        /// A revoke waiting for the lease's running commands to finish (`departing`).
        public internal(set) var revokeAtIdle: WorkspaceLeaseEndReason?
        /// P11 admits one backend run for the life of a .run hold, including reconnects.
        public internal(set) var runExecID: UUID? = nil

        public var borrowerDeviceID: String { lease.borrowerDeviceID }
        public var isLive: Bool {
            if case .fenced = state { return false }
            return true
        }
    }

    /// The end of a lease, and what the caller must do about it.
    public struct Revocation: Sendable, Equatable {
        public let lease: MeshWorkspaceLease
        /// The provider's hold, to release when ``releasesLocal``.
        public let localHold: WorkspaceLease
        public let reason: WorkspaceLeaseEndReason
        /// Running commands to kill.
        public let killExecs: [UUID]
        /// Whether to release the local lease now. False for a fenced lease, whose guest stays
        /// warm for adoption (``Tick/reaped`` releases it later).
        public let releasesLocal: Bool

        /// The event to send the borrower (none is owed for `released`, which it asked for, but
        /// sending one is harmless).
        public var end: WorkspaceLeaseEnd { WorkspaceLeaseEnd(leaseID: lease.id, reason: reason) }
    }

    /// The answer to an offer.
    public enum Decision: Sendable, Equatable {
        /// A re-sent offer for a lease already granted: send the same grant again.
        case regrant(WorkspaceLeaseGrant)
        /// Resolve and acquire the workspace locally, then ``record(_:local:architecture:emulated:guestWorktreePath:now:)``.
        case acquire
        /// Re-acquire on the prior lease's warm guest (same workspace), then record; the prior's
        /// local lease is released by `record`.
        case adopt(prior: MeshWorkspaceLease)
        case refuse(WorkspaceLeaseRefusal)
    }

    public struct Admission: Sendable, Equatable {
        public let decision: Decision
        /// Older leases the offer's newer owner generation fenced.
        public let revocations: [Revocation]
    }

    /// The answer to a command request.
    public enum ExecAdmission: Sendable, Equatable {
        case run
        /// Hold the command until the lane checkout applied `opSeq`, or until `deadline`.
        case waitForLane(opSeq: UInt64, deadline: Date)
        /// A command id this lease has seen: ignore it.
        case duplicate
        /// Answer with a revoke carrying `reason` (an ended lease), or ignore an unknown lease.
        case ended(WorkspaceLeaseEndReason)
        case unknownLease
        case runAlreadyStarted
    }

    /// What the clock produced.
    public struct Tick: Sendable, Equatable {
        public var revocations: [Revocation] = []
        /// Fenced leases past adoption: release these provider holds (and the guests' warmth).
        public var reaped: [WorkspaceLease] = []
        /// Heartbeats owed, by borrower device id.
        public var heartbeats: [String: LeaseHeartbeat] = [:]
        /// Held commands whose barrier expired: run them now.
        public var released: [LeaseExecRequest] = []
        /// Leases that just became orphaned (for diagnostics).
        public var orphaned: [UUID] = []
    }

    private struct Waiting: Sendable, Equatable {
        let request: LeaseExecRequest
        let opSeq: UInt64
        let deadline: Date
    }

    public let grantorDeviceID: String
    /// This node's boot instance; every grant carries it, and a resume naming another is refused.
    public let grantorEpoch: String
    public var configuration: WorkspaceLeaseConfiguration
    public private(set) var entries: [UUID: Entry] = [:]
    /// The highest owner generation observed per session (the grantor's fence view).
    public private(set) var fences: [SessionID: UInt64] = [:]
    private var tombstones: [UUID: WorkspaceLeaseEndReason] = [:]
    private var tombstoneOrder: [UUID] = []
    private var lastSentAt: [String: Date] = [:]
    private var waiting: [Waiting] = []
    private static let tombstoneLimit = 4096

    public init(
        grantorDeviceID: String, grantorEpoch: String,
        configuration: WorkspaceLeaseConfiguration = .default
    ) {
        self.grantorDeviceID = grantorDeviceID
        self.grantorEpoch = grantorEpoch
        self.configuration = configuration
    }

    public func entry(_ leaseID: UUID) -> Entry? { entries[leaseID] }
    public func endReason(_ leaseID: UUID) -> WorkspaceLeaseEndReason? { tombstones[leaseID] }

    /// Live (not fenced) leases granted to `borrower`.
    public func liveLeases(of borrower: String) -> [MeshWorkspaceLease] {
        entries.values.filter { $0.borrowerDeviceID == borrower && $0.isLive }
            .map(\.lease).sorted { $0.grantedAt == $1.grantedAt ? $0.id.uuidString < $1.id.uuidString : $0.grantedAt < $1.grantedAt }
    }

    // MARK: - Offers

    /// Admit an offer from `borrower`. Folds the offer's owner generation into the fence view
    /// first, so an offer from a newer owner fences the old owner's leases in the same step.
    public mutating func admit(
        _ offer: WorkspaceLeaseOffer, from borrower: String, now: Date
    ) -> Admission {
        if let existing = entries[offer.leaseID] {
            guard existing.borrowerDeviceID == borrower, existing.sessionID == offer.sessionID,
                existing.lease.local.ownerGeneration == offer.ownerGeneration
            else { return Admission(decision: .refuse(.duplicateLease), revocations: []) }
            if case .fenced = existing.state {
                return Admission(decision: .refuse(.fenced), revocations: [])
            }
            heard(from: borrower, now: now)
            return Admission(decision: .regrant(existing.lease.grant), revocations: [])
        }
        if tombstones[offer.leaseID] != nil {
            return Admission(decision: .refuse(.duplicateLease), revocations: [])
        }
        guard offer.spec.isLeasable else {
            return Admission(decision: .refuse(.unsupportedClass), revocations: [])
        }
        var revocations: [Revocation] = []
        if let generation = offer.ownerGeneration {
            if let known = fences[offer.sessionID], generation < known {
                return Admission(decision: .refuse(.fenced), revocations: [])
            }
            revocations = observeOwnerGeneration(generation, for: offer.sessionID, now: now)
        }
        heard(from: borrower, now: now)
        guard let adopt = offer.adopt else {
            return Admission(decision: .acquire, revocations: revocations)
        }
        guard let prior = entries[adopt.priorLeaseID], prior.sessionID == offer.sessionID,
            case .fenced(let at, _) = prior.state,
            now.timeIntervalSince(at) < configuration.adoptionGrace,
            prior.lease.local.workspace.name == offer.spec.logicalName,
            prior.lease.local.workspace.workspaceClass.rawValue == offer.spec.workspaceClass
        else { return Admission(decision: .refuse(.adoptionExpired), revocations: revocations) }
        return Admission(decision: .adopt(prior: prior.lease), revocations: revocations)
    }

    /// Record a grant after the local acquisition succeeded. `local` is the provider's hold; the
    /// mesh lease carries it verbatim under the offer's lease id, which the borrower chose, so the
    /// id names the lease on both hosts. For an adoption, the prior lease is retired (tombstoned)
    /// and its provider hold returned for the caller to release, now superseded by `local` on the
    /// same guest.
    public mutating func record(
        _ offer: WorkspaceLeaseOffer, from borrower: String, local: WorkspaceLease,
        architecture: String, emulated: Bool = false, guestWorktreePath: String? = nil, now: Date
    ) -> (grant: WorkspaceLeaseGrant, retiredPrior: WorkspaceLease?) {
        let identified = WorkspaceLease(
            id: offer.leaseID, workspace: local.workspace, physicalName: local.physicalName,
            generation: local.generation, owner: local.owner,
            ownerGeneration: local.ownerGeneration, kind: local.kind, acquiredAt: local.acquiredAt)
        let lease = MeshWorkspaceLease(
            local: identified, grantorDeviceID: grantorDeviceID, borrowerDeviceID: borrower,
            grantorEpoch: grantorEpoch, architecture: architecture, emulated: emulated,
            guestWorktreePath: guestWorktreePath, grantedAt: now)
        entries[lease.id] = Entry(
            lease: lease, localHold: local, sessionID: offer.sessionID, state: .active,
            lastHeardAt: now, running: [], seen: [], revokeAtIdle: nil)
        var retired: WorkspaceLease?
        if let priorID = offer.adopt?.priorLeaseID, let prior = entries[priorID],
            case .fenced = prior.state
        {
            retired = prior.localHold
            remove(priorID, reason: .fenced)
        }
        return (lease.grant, retired)
    }

    // MARK: - The fence

    /// Fold an owner generation observed for `session` (an offer, gossip, a summary). A newer one
    /// fences every live lease of the session at an older generation: their commands are killed
    /// and their guests kept warm for adoption. Leases without a generation are never fenced.
    public mutating func observeOwnerGeneration(
        _ generation: UInt64, for session: SessionID, now: Date
    ) -> [Revocation] {
        if let known = fences[session], known >= generation { return [] }
        fences[session] = generation
        var revocations: [Revocation] = []
        for id in entries.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var entry = entries[id], entry.sessionID == session, entry.isLive,
                let mine = entry.lease.local.ownerGeneration, mine < generation
            else { continue }
            let kills = entry.running.sorted { $0.uuidString < $1.uuidString }
            entry.state = .fenced(at: now, generation: generation)
            entry.running = []
            entry.revokeAtIdle = nil
            entries[id] = entry
            waiting.removeAll { $0.request.leaseID == id }
            revocations.append(Revocation(
                lease: entry.lease, localHold: entry.localHold, reason: .fenced, killExecs: kills,
                releasesLocal: false))
        }
        return revocations
    }

    // MARK: - Liveness

    /// Any input from `borrower` (an ack, a command, an offer) renews all of its leases and
    /// returns orphaned ones to active.
    public mutating func heard(from borrower: String, now: Date) {
        for (id, var entry) in entries where entry.borrowerDeviceID == borrower && entry.isLive {
            entry.lastHeardAt = now
            entry.state = .active
            entries[id] = entry
        }
    }

    /// A reconnecting borrower's `viewOpen.resume`. True when it names this node's epoch, so its
    /// leases continue (and are renewed); false when the grantor restarted since, so the borrower
    /// must treat every lease on the channel as lost.
    public mutating func resume(borrower: String, epoch: String, now: Date) -> Bool {
        guard epoch == grantorEpoch else { return false }
        heard(from: borrower, now: now)
        return true
    }

    /// A frame went to `borrower`; the idle heartbeat timer restarts.
    public mutating func noteSent(to borrower: String, now: Date) {
        lastSentAt[borrower] = now
    }

    /// The heartbeat for `borrower`: this epoch and the live leases it holds here.
    public func heartbeat(for borrower: String) -> LeaseHeartbeat {
        LeaseHeartbeat(grantorEpoch: grantorEpoch, leaseIDs: liveLeases(of: borrower).map(\.id))
    }

    // MARK: - Commands

    /// Admit a command. With a lane cursor the grantor's checkout has not reached, the command is
    /// held until ``laneApplied(through:now:)`` or the barrier deadline (``Tick/released``).
    public mutating func admitExec(
        _ request: LeaseExecRequest, laneAppliedOpSeq: UInt64?, now: Date
    ) -> ExecAdmission {
        guard var entry = entries[request.leaseID] else {
            if let reason = tombstones[request.leaseID] { return .ended(reason) }
            return .unknownLease
        }
        guard entry.isLive else { return .ended(.fenced) }
        if let pending = entry.revokeAtIdle { return .ended(pending) }
        heard(from: entry.borrowerDeviceID, now: now)
        entry = entries[request.leaseID] ?? entry
        guard entry.seen.insert(request.execID).inserted else { return .duplicate }
        if request.run != nil {
            guard entry.runExecID == nil, entry.running.isEmpty else { return .runAlreadyStarted }
            entry.runExecID = request.execID
        } else if entry.runExecID != nil { return .runAlreadyStarted }
        if let wanted = request.laneOpSeq, laneAppliedOpSeq.map({ $0 < wanted }) ?? true {
            let deadline = now.addingTimeInterval(configuration.execBarrier)
            waiting.append(Waiting(request: request, opSeq: wanted, deadline: deadline))
            entries[request.leaseID] = entry
            return .waitForLane(opSeq: wanted, deadline: deadline)
        }
        entry.running.insert(request.execID)
        entries[request.leaseID] = entry
        return .run
    }

    /// The lane checkout applied through `opSeq` for `session`: held commands it satisfies run now.
    public mutating func laneApplied(
        through opSeq: UInt64, session: SessionID, now: Date
    ) -> [LeaseExecRequest] {
        let leases = Set(entries.filter { $0.value.sessionID == session }.keys)
        return releaseWaiting { leases.contains($0.request.leaseID) && $0.opSeq <= opSeq }
    }

    /// A command finished (or failed to start). Returns a deferred revoke that was waiting for the
    /// lease to go idle.
    public mutating func execFinished(leaseID: UUID, execID: UUID, now: Date) -> Revocation? {
        guard var entry = entries[leaseID] else { return nil }
        entry.running.remove(execID)
        entries[leaseID] = entry
        if entry.running.isEmpty, let reason = entry.revokeAtIdle {
            return revoke(leaseID, reason: reason, now: now)
        }
        return nil
    }

    // MARK: - Ending

    /// The borrower released the lease. Idempotent: nil for an unknown or ended lease.
    public mutating func release(_ leaseID: UUID, now: Date) -> Revocation? {
        guard let entry = entries[leaseID] else { return nil }
        if case .fenced = entry.state {
            remove(leaseID, reason: .released)
            return Revocation(
                lease: entry.lease, localHold: entry.localHold, reason: .released, killExecs: [],
                releasesLocal: true)
        }
        return end(leaseID, reason: .released)
    }

    /// End a lease for `reason`. `capacityReclaimed` is refused (nil) while a command runs, and
    /// `departing` waits for the running commands to finish (``execFinished(leaseID:execID:now:)``
    /// returns it); every other reason ends the lease now.
    public mutating func revoke(
        _ leaseID: UUID, reason: WorkspaceLeaseEndReason, now: Date
    ) -> Revocation? {
        guard var entry = entries[leaseID], entry.isLive else { return nil }
        if !entry.running.isEmpty {
            if reason == .capacityReclaimed { return nil }
            if reason == .departing {
                entry.revokeAtIdle = reason
                entries[leaseID] = entry
                return nil
            }
        }
        return end(leaseID, reason: reason)
    }

    /// Advance the clock: orphan silent borrowers, reap orphans past their grace and fenced leases
    /// past adoption, owe heartbeats on idle channels, and run held commands past their barrier.
    public mutating func tick(now: Date) -> Tick {
        var tick = Tick()
        tick.released = releaseWaiting { $0.deadline <= now }
        for id in entries.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var entry = entries[id] else { continue }
            switch entry.state {
            case .active:
                if now.timeIntervalSince(entry.lastHeardAt) >= configuration.orphanAfter {
                    entry.state = .orphaned(since: now)
                    entries[id] = entry
                    tick.orphaned.append(id)
                }
            case .orphaned(let since):
                if now.timeIntervalSince(since) >= configuration.orphanGrace,
                    let revocation = end(id, reason: .orphaned)
                {
                    tick.revocations.append(revocation)
                }
            case .fenced(let at, _):
                if now.timeIntervalSince(at) >= configuration.adoptionGrace {
                    remove(id, reason: .fenced)
                    tick.reaped.append(entry.localHold)
                }
            }
        }
        let borrowers = Set(entries.values.filter(\.isLive).map(\.borrowerDeviceID))
        for borrower in borrowers {
            let last = lastSentAt[borrower] ?? .distantPast
            if now.timeIntervalSince(last) >= configuration.heartbeatInterval {
                tick.heartbeats[borrower] = heartbeat(for: borrower)
                lastSentAt[borrower] = now
            }
        }
        return tick
    }

    /// The next time ``tick(now:)`` has something to do, or nil when nothing is pending.
    public func nextDeadline(after now: Date) -> Date? {
        var deadlines = waiting.map(\.deadline)
        var borrowers = Set<String>()
        for entry in entries.values {
            switch entry.state {
            case .active:
                deadlines.append(entry.lastHeardAt.addingTimeInterval(configuration.orphanAfter))
                borrowers.insert(entry.borrowerDeviceID)
            case .orphaned(let since):
                deadlines.append(since.addingTimeInterval(configuration.orphanGrace))
                borrowers.insert(entry.borrowerDeviceID)
            case .fenced(let at, _):
                deadlines.append(at.addingTimeInterval(configuration.adoptionGrace))
            }
        }
        for borrower in borrowers {
            let last = lastSentAt[borrower] ?? .distantPast
            deadlines.append(max(last.addingTimeInterval(configuration.heartbeatInterval), now))
        }
        return deadlines.min()
    }

    /// The grantor's reaper after a restart: leases recorded under any epoch but `currentEpoch`
    /// are torn down, never resumed (§1.6 "Grantor dies").
    public static func staleLeases(
        _ leases: [MeshWorkspaceLease], currentEpoch: String
    ) -> [MeshWorkspaceLease] {
        leases.filter { $0.grantorEpoch != currentEpoch }
    }

    // MARK: - Private

    private mutating func end(_ leaseID: UUID, reason: WorkspaceLeaseEndReason) -> Revocation? {
        guard let entry = entries[leaseID] else { return nil }
        remove(leaseID, reason: reason)
        return Revocation(
            lease: entry.lease, localHold: entry.localHold, reason: reason,
            killExecs: entry.running.sorted { $0.uuidString < $1.uuidString }, releasesLocal: true)
    }

    private mutating func remove(_ leaseID: UUID, reason: WorkspaceLeaseEndReason) {
        entries[leaseID] = nil
        waiting.removeAll { $0.request.leaseID == leaseID }
        if tombstones.updateValue(reason, forKey: leaseID) == nil {
            tombstoneOrder.append(leaseID)
            if tombstoneOrder.count > Self.tombstoneLimit {
                tombstones[tombstoneOrder.removeFirst()] = nil
            }
        }
    }

    private mutating func releaseWaiting(
        where shouldRelease: (Waiting) -> Bool
    ) -> [LeaseExecRequest] {
        var released: [LeaseExecRequest] = []
        var kept: [Waiting] = []
        for waiter in waiting {
            if shouldRelease(waiter), var entry = entries[waiter.request.leaseID], entry.isLive {
                entry.running.insert(waiter.request.execID)
                entries[waiter.request.leaseID] = entry
                released.append(waiter.request)
            } else if entries[waiter.request.leaseID] != nil {
                kept.append(waiter)
            }
        }
        waiting = kept
        return released
    }
}
