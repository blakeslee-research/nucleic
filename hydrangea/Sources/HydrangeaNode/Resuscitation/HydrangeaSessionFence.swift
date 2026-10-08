import Foundation
import HydrangeaProtocol

/// What observing another host's stamp for a session means for this host.
public enum HydrangeaSessionFenceVerdict: Sendable, Equatable {
    /// This host has no row for the session, so there is nothing to fence.
    case untracked
    /// The observed stamp does not outrank the stored one. Nothing changes.
    case current
    /// A newer stamp for a session this host did not own was stored. Nothing to demote.
    case recorded(SessionOwnership)
    /// This host owned the session and has been outranked. It must stop the session, tombstone
    /// it as moved to `ownerDeviceID`, and discard whatever it produced after the claim (§4.2).
    case superseded(SessionOwnership)
}

/// The outcome of this host claiming a session.
public enum HydrangeaSessionClaimResult: Sendable, Equatable {
    case untracked
    /// This host now owns the session at the returned stamp.
    case won(SessionOwnership)
    /// A stamp that outranks this host's claim was already stored; it is returned.
    case lost(SessionOwnership)
}

/// The session owner-generation fence (docs/AGENT_RESUSCITATION.md §4): the decision layer over
/// `HydrangeaSessionOwnershipPersistence`. The store tombstones a superseded session in the same
/// write as the claim; a `.superseded` verdict is the caller's cue to stop the live session.
public struct HydrangeaSessionFence: Sendable {
    public let localDeviceID: String
    private let persistence: any HydrangeaSessionOwnershipPersistence
    /// The node's clock, so drills can run the fence on virtual time.
    private let now: @Sendable () -> Date

    public init(
        localDeviceID: String, persistence: any HydrangeaSessionOwnershipPersistence,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.localDeviceID = localDeviceID
        self.persistence = persistence
        self.now = now
    }

    /// Folds a stamp seen on the gossip (or a reconcile) into the stored one.
    public func observe(
        sessionID: SessionID, _ observed: SessionOwnership
    ) async throws -> HydrangeaSessionFenceVerdict {
        guard let before = try await persistence.sessionOwnership(id: sessionID) else {
            return .untracked
        }
        guard observed.outranks(before) else { return .current }
        guard let after = try await persistence.claimSession(
            id: sessionID, observed, at: now())
        else {
            return .untracked
        }
        // Judge by the stored result, not by `observed`: a concurrent write may have landed a
        // still higher stamp between the read and the compare-and-set.
        if after.ownerDeviceID == localDeviceID { return .current }
        return before.ownerDeviceID == localDeviceID ? .superseded(after) : .recorded(after)
    }

    /// Takes the session over at one generation above the stored stamp.
    public func claim(sessionID: SessionID) async throws -> HydrangeaSessionClaimResult {
        guard let before = try await persistence.sessionOwnership(id: sessionID) else {
            return .untracked
        }
        let proposed = SessionOwnership.claim(by: localDeviceID, over: before)
        guard let after = try await persistence.claimSession(
            id: sessionID, proposed, at: now())
        else {
            return .untracked
        }
        return after == proposed ? .won(after) : .lost(after)
    }

    /// Whether this host may run the session: it holds the stored stamp. A host that was
    /// superseded while it was down answers `false` here on relaunch, before it writes anything.
    public func mayRun(sessionID: SessionID) async throws -> Bool {
        guard let stored = try await persistence.sessionOwnership(id: sessionID) else {
            return false
        }
        return stored.ownerDeviceID == localDeviceID
    }
}
