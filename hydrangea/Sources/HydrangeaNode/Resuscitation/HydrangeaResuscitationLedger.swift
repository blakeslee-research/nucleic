import Foundation
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaMesh

/// A peer's session this Mac could rebuild if the peer died (docs/AGENT_RESUSCITATION.md §10
/// item 2): the owner's last stamped summary, kept after the peer disconnects because the live
/// presence list is cleared at that moment.
public struct HydrangeaResuscitationCandidate: Codable, Sendable, Equatable {
    public let summary: WireSessionSummary
    /// The owner's stamp. Always present: a summary without one came from a pre-fence build and
    /// never becomes a candidate (decision 2).
    public let ownership: SessionOwnership
    public let observedAt: Date

    public init?(summary: WireSessionSummary, observedAt: Date) {
        guard let ownership = summary.ownership else { return nil }
        self.summary = summary
        self.ownership = ownership
        self.observedAt = observedAt
    }

    public var sessionID: SessionID { summary.sessionID }
    public var ownerDeviceID: String { ownership.ownerDeviceID }
}

/// What one peer currently publishes, as the ledger needs it.
public struct HydrangeaResuscitationPeerView: Sendable, Equatable {
    public let deviceID: String
    public let connected: Bool
    /// Whether `sessions` is a list the peer actually sent on this connection. A peer is
    /// connected from its welcome, but its `.sessionList` arrives later (seconds later for a big
    /// list), and until then `sessions` is empty or held over. Only a received list may remove
    /// candidates (Canary 1041: an unreceived empty list wiped the standby ledger). Deliberately
    /// without a default: a caller must say where it learned this.
    public let listed: Bool
    public let sessions: [WireSessionSummary]

    public init(
        deviceID: String, connected: Bool, listed: Bool, sessions: [WireSessionSummary]
    ) {
        self.deviceID = deviceID
        self.connected = connected
        self.listed = listed
        self.sessions = sessions
    }

    /// The view of a mesh peer's presence: `listed` is its `sessionListReceived`.
    public init(presence: PeerClient.PeerPresence) {
        self.init(
            deviceID: presence.deviceID, connected: presence.connected,
            listed: presence.sessionListReceived, sessions: presence.sessions)
    }
}

/// Why a candidate can or cannot be resuscitated here right now.
public enum HydrangeaResuscitationEligibility: Sendable, Equatable {
    case eligible
    /// This Mac's transcript mirror is missing events the owner had published.
    case mirrorIncomplete(held: UInt64, needed: UInt64)
    /// Neither the project's shards nor a clone URL is available here to rebuild the code.
    case noCodeSource
    /// The owner opted the project out of resuscitation (decision 5).
    case optedOut
}

/// Keeps the candidate ledger in step with peer presence. Pure: it decides, the port stores.
public enum HydrangeaResuscitationLedger {
    public struct Changes: Sendable, Equatable {
        public var upserts: [HydrangeaResuscitationCandidate] = []
        public var removals: Set<SessionID> = []

        public init(
            upserts: [HydrangeaResuscitationCandidate] = [], removals: Set<SessionID> = []
        ) {
            self.upserts = upserts
            self.removals = removals
        }

        public var isEmpty: Bool { upserts.isEmpty && removals.isEmpty }
    }

    /// Folds peer views into `known` (the stored candidates, by session). Every connected peer's
    /// rows add and update candidates, whether or not its list has arrived on this connection:
    /// held-over rows are that peer's own last summaries, so they may nominate and refresh. Only a
    /// connected peer's *received* list (`listed`) may remove: a session it no longer lists,
    /// tombstones, archives or publishes without a stamp stops being a candidate. Until the list
    /// arrives the peer removes nothing (Canary 1041: its empty or held-over rows say nothing
    /// about what it dropped); gating additions on the flag too froze the ledger whenever the
    /// flag went missing (Canary 1042). A disconnected peer changes nothing, because keeping its
    /// sessions is the ledger's whole purpose. A peer may only nominate sessions it owns itself.
    /// An unchanged summary is not rewritten.
    public static func reconcile(
        peers: [HydrangeaResuscitationPeerView],
        known: [SessionID: HydrangeaResuscitationCandidate],
        now: Date
    ) -> Changes {
        var changes = Changes()
        for peer in peers where peer.connected {
            var listed: Set<SessionID> = []
            for summary in peer.sessions {
                listed.insert(summary.sessionID)
                let live = summary.movedTo == nil && !summary.archived
                guard live, let stamp = summary.ownership, stamp.ownerDeviceID == peer.deviceID,
                      let candidate = HydrangeaResuscitationCandidate(
                          summary: summary, observedAt: now)
                else {
                    if peer.listed, known[summary.sessionID]?.ownerDeviceID == peer.deviceID {
                        changes.removals.insert(summary.sessionID)
                    }
                    continue
                }
                if known[summary.sessionID]?.summary != summary {
                    changes.upserts.append(candidate)
                }
            }
            guard peer.listed else { continue }
            for (id, candidate) in known
            where candidate.ownerDeviceID == peer.deviceID && !listed.contains(id) {
                changes.removals.insert(id)
            }
        }
        return changes
    }

    /// The peers `reconcile` defers removals for: connected, but their session list has not
    /// arrived on this connection. Sorted by device ID. The ledger is pure, so its caller logs
    /// this (the app's `foldHydrangeaPeerSnapshot`, once per connection and peer).
    public static func removalsDeferred(peers: [HydrangeaResuscitationPeerView]) -> [String] {
        peers.filter { $0.connected && !$0.listed }.map(\.deviceID).sorted()
    }

    /// Whether `candidate` can be rebuilt here. `heldSeq` is this Mac's contiguous mirror prefix
    /// for the session and `mirrorRevertEpoch` the revert epoch it was synced at; `hasShards`
    /// means this Mac holds the project's Hydrangea streams; `hasCloneURL` means the git
    /// fallback can at least fetch the pushed branch.
    public static func eligibility(
        of candidate: HydrangeaResuscitationCandidate, heldSeq: UInt64,
        mirrorRevertEpoch: UInt64?, hasShards: Bool, hasCloneURL: Bool, optedOut: Bool
    ) -> HydrangeaResuscitationEligibility {
        if optedOut { return .optedOut }
        // A mirror synced under another revert epoch may hold pre-revert events at reused seqs,
        // so it is no more complete than an empty one. A mirror with no recorded epoch predates
        // the field and matches only an owner that never reverted.
        let epochMatches = candidate.summary.revertEpoch.map { $0 == (mirrorRevertEpoch ?? 0) }
            ?? true
        if !epochMatches || heldSeq < candidate.summary.lastSeq {
            return .mirrorIncomplete(
                held: epochMatches ? heldSeq : 0, needed: candidate.summary.lastSeq)
        }
        if !hasShards && !hasCloneURL { return .noCodeSource }
        return .eligible
    }
}

/// Where the candidate ledger persists. The node defines it and the host implements it, like
/// `HydrangeaSessionOwnershipPersistence`.
public protocol HydrangeaResuscitationCandidatePersistence: Sendable {
    func resuscitationCandidates() async throws -> [HydrangeaResuscitationCandidate]
    /// Applies one reconcile pass in a single transaction.
    func applyResuscitationCandidateChanges(_ changes: HydrangeaResuscitationLedger.Changes)
        async throws
}
