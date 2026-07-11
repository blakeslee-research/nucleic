import Foundation

/// Mesh dispatch — routing a new chat to "whatever runner fits" (mesh casting's
/// `runner.presence` state channel + the acknowledged `startChat` verb).
///
/// The dispatcher is the chooser: it ranks candidates locally and sends a directed
/// `startChat(requestID:)` to ONE host at a time — never a claim-race over casts. Convergence
/// contract: the target treats a repeated `requestID` as the same dispatch (acks the existing
/// session, starts nothing), so a timeout is retried once against the SAME candidate before
/// moving on, and at most one session exists per (candidate, requestID).
///
/// Pure and platform-neutral (lives here, not in NucleicCore) so the Mac cockpit and the
/// iPhone rank identically.
public enum MeshDispatchScorer {
    /// One rankable host: its presence card plus what only the dispatcher knows — whether it
    /// currently holds a live connection to it, and the capability its welcome advertised.
    public struct Candidate: Sendable, Equatable {
        public let hostID: String
        public let presence: RunnerPresence
        /// The dispatcher can reach it right now (its own live socket — presence casts are
        /// capability metadata, not liveness).
        public let live: Bool
        /// The host advertised `canAcknowledgeDispatch` (from its welcome).
        public let canAcknowledgeDispatch: Bool

        public init(
            hostID: String, presence: RunnerPresence, live: Bool, canAcknowledgeDispatch: Bool
        ) {
            self.hostID = hostID
            self.presence = presence
            self.live = live
            self.canAcknowledgeDispatch = canAcknowledgeDispatch
        }
    }

    /// A ranked pick: the host and the project id to name in its `StartChatRequest` — the
    /// TARGET host's own project id for the matching repo (ids differ across hosts).
    public struct Pick: Sendable, Equatable {
        public let hostID: String
        public let projectID: ProjectID
        public init(hostID: String, projectID: ProjectID) {
            self.hostID = hostID
            self.projectID = projectID
        }
    }

    /// Rank the eligible candidates for dispatching a chat on `project`, best first.
    ///
    /// Eligibility: live, acknowledging, accepting, agent-capable, session-owning kind, the
    /// requested backend available (when the candidate reports its backends), under capacity,
    /// not excluded (cooldown), and **holding the project** (descriptor identity: UUID → root
    /// commit → normalized remote — the same matching session transfer uses).
    ///
    /// Order (ascending): load ratio (active / maxConcurrent, unbounded ⇒ assume 8), then a
    /// Mac-over-cloud bias on near ties (keep work near the user), then hostID (determinism).
    public static func rank(
        candidates: [Candidate], project: ProjectDescriptor, backend: BackendID?,
        excluding: Set<String> = []
    ) -> [Pick] {
        struct Scored {
            let pick: Pick
            let loadRatio: Double
            let kind: PeerKind
            let hostID: String
        }
        let scored: [Scored] = candidates.compactMap { candidate in
            guard candidate.live, candidate.canAcknowledgeDispatch,
                  !excluding.contains(candidate.hostID),
                  candidate.presence.acceptsMeshDispatch,
                  candidate.presence.canRunAgents,
                  candidate.presence.kind.canOwnSessions
            else { return nil }
            if let backend, !candidate.presence.backends.isEmpty,
               !candidate.presence.backends.contains(backend) { return nil }
            if let cap = candidate.presence.maxConcurrent,
               candidate.presence.activeSessionCount >= cap { return nil }
            guard let match = candidate.presence.projects.first(where: { $0.matches(project) })
            else { return nil }
            let denominator = Double(candidate.presence.maxConcurrent ?? 8)
            return Scored(
                pick: Pick(hostID: candidate.hostID, projectID: match.projectID),
                loadRatio: Double(candidate.presence.activeSessionCount) / max(denominator, 1),
                kind: candidate.presence.kind,
                hostID: candidate.hostID)
        }
        return scored.sorted { a, b in
            // Near-tied load (within 0.1): prefer a Mac over a cloud runner.
            if abs(a.loadRatio - b.loadRatio) <= 0.1, a.kind != b.kind {
                if a.kind == .mac { return true }
                if b.kind == .mac { return false }
            }
            if a.loadRatio != b.loadRatio { return a.loadRatio < b.loadRatio }
            return a.hostID < b.hostID
        }.map(\.pick)
    }
}
