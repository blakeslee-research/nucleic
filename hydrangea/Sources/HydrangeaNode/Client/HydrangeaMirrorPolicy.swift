import Foundation
import HydrangeaProtocol
import HydrangeaMirror

/// Node-owned transcript-mirroring policy (HYDRANGEA_SDK_DESIGN §5.5). Owns, for one client
/// generation, what the app used to own as its transcript-sync coordinator, its periodic
/// reconcile ticker, and its presence-driven reconcile pass. The app keeps only UI folding.
///
/// Policy, not storage: the `TranscriptMirrorStore` is borrowed (HYDRANGEA_SDK_DESIGN §3.2) and
/// outlives every generation this actor is created for, so nothing here constructs, migrates or
/// tears down a store. A generation with no store injected never constructs this actor at all,
/// which is what keeps mirroring inert for an embedder that owns its own.
package actor HydrangeaMirrorPolicy {
    private let coordinator: TranscriptSyncCoordinator
    private let tick: Duration
    private var ticker: Task<Void, Never>?
    /// The node's own last presence snapshot. `prioritize` derives its candidates from this rather
    /// than taking them from the caller, so live mesh state never crosses the node facade.
    private var lastSnapshot: HydrangeaPeerSnapshot?

    package init(
        store: TranscriptMirrorStore,
        fetch: @escaping @Sendable (SessionID, UInt64, String) async
            -> AsyncStream<TranscriptFetchUpdate>,
        tick: Duration = .seconds(90),
        maxConcurrent: Int = 3
    ) {
        self.coordinator = TranscriptSyncCoordinator(
            mirrorStore: store, maxConcurrent: maxConcurrent, fetch: fetch)
        self.tick = tick
    }

    /// Install the periodic re-scan for this generation. Idempotent.
    package func start() {
        guard ticker == nil else { return }
        let interval = tick
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.reconcileFromLastSnapshot()
            }
        }
    }

    /// Cancel the ticker and drop the retained presence. Idempotent; every stop path calls it.
    /// The borrowed store is deliberately untouched — it outlives this generation.
    package func stop() {
        ticker?.cancel()
        ticker = nil
        lastSnapshot = nil
    }

    /// Diagnostics/tests: true while this generation's ticker is installed.
    package var isTicking: Bool { ticker != nil }

    /// Sessions whose standby lane stream writes the mirror here (B5 §3.5): both the presence
    /// pass and the tick skip them, so two writers never append one mirror. The lane service sets
    /// the whole set whenever it changes, and an empty set once a stream ends.
    private var streamed: Set<SessionID> = []

    package func excluding(streamed sessions: Set<SessionID>) {
        streamed = sessions
    }

    /// One reconcile pass driven by the node's own presence. Proactive backfill is restricted to
    /// LAN/Tailnet holders — the relay stays on-demand only (bandwidth/cost).
    package func reconcile(from snapshot: HydrangeaPeerSnapshot) async {
        lastSnapshot = snapshot
        let candidates = Self.directCandidates(snapshot.peers)
        var refs: [TranscriptSyncCoordinator.SessionRef] = []
        for peer in snapshot.peers where peer.connected {
            for summary in peer.sessions where !streamed.contains(summary.sessionID) {
                refs.append(TranscriptSyncCoordinator.SessionRef(
                    sessionID: summary.sessionID, lastSeq: summary.lastSeq,
                    revertEpoch: summary.revertEpoch,
                    archived: summary.archived, ownerDeviceID: peer.deviceID))
            }
        }
        guard !refs.isEmpty else { return }
        await coordinator.sync(sessions: refs, candidates: candidates)
    }

    /// Interactive open: promote `ref` ahead of speculative mirror work and return only when the
    /// fetch it joined (or started) has settled. Candidates come from the last presence snapshot,
    /// relay-excluded; with no direct holder connected this returns immediately without
    /// registering a completion waiter, which is exactly the app's empty-candidates path.
    package func prioritize(_ ref: TranscriptSyncCoordinator.SessionRef) async {
        let candidates = Self.directCandidates(lastSnapshot?.peers ?? [])
        guard !candidates.isEmpty else { return }
        await coordinator.prioritize(ref, candidates: candidates)
    }

    private func reconcileFromLastSnapshot() async {
        guard let snapshot = lastSnapshot else { return }
        await reconcile(from: snapshot)
    }

    /// Proactive backfill talks only to LAN/Tailnet holders; relay peers stay on-demand. Kept
    /// byte-for-byte identical to the app's own filter so the rule cannot drift between the two
    /// sites that enforce it.
    private static func directCandidates(_ peers: [MeshPeer]) -> [String] {
        peers
            .filter { $0.connected && $0.transport != nil && $0.transport != .relay }
            .map(\.deviceID)
    }
}
