import Foundation
import HydrangeaProtocol
import HydrangeaMesh

// Tenancy T4 (plan §7.2.3): what the node view layer (`View/HydrangeaNodeView.swift`) reads of the node, and its path to
// `PeerClient`. Package access only; nothing here is SDK surface.
//
// The layer never reads `events` (one reader, the app's or the daemon's drain): it reads the snapshot and the runner
// cards here and parks on `viewChanges`. Every forward goes through the committed client and is fenced by its generation,
// as `HydrangeaNodeClientLease` is; none of them can reach `closeRemoteSession()`, which ends every open remote session.
extension HydrangeaNode {
    /// The latest published peer snapshot (nil before the first one and after an identity reset).
    package func viewPeerSnapshot() -> HydrangeaPeerSnapshot? {
        peerSnapshot
    }

    /// The folded runner cards by host ID.
    package func viewRunnerPresences() -> [String: RunnerPresence] {
        runnerPresenceByHost
    }

    /// Where the view layer's log lines go: the node's diagnostics log, client subsystem. No secrets or transcript
    /// content are ever written through it.
    nonisolated package func viewLogSink() -> @Sendable (String) -> Void {
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        return { message in
            log.append(subsystem: .client, message: message, at: clock.now())
        }
    }

    /// Opens one remote session on the committed client and names the generation it was opened on. nil when no client
    /// is committed, or when the generation was replaced while it opened (that subscription is closed again, by its
    /// key only).
    package func viewOpenRemoteSession(
        _ sessionID: SessionID, on deviceID: String, sinceSeq: UInt64?
    ) async -> (generationID: UInt64, updates: AsyncStream<PeerClient.RemoteSessionUpdate>)? {
        guard let client = currentCommittedClient() else { return nil }
        let generationID = client.generationID
        let updates = await client.runtime.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            await client.runtime.closeRemoteSession(sessionID, on: deviceID)
            return nil
        }
        return (generationID, updates)
    }

    /// Unsubscribes one remote session and leaves every other open remote session alone. With `generationID`, only
    /// while that generation is still the committed one (a retired client's subscriptions died with it).
    package func viewCloseRemoteSession(
        _ sessionID: SessionID, on deviceID: String, generationID: UInt64? = nil
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else { return }
        await client.runtime.closeRemoteSession(sessionID, on: deviceID)
    }

    /// A transcript fetch on the committed client; an immediately `disconnected` stream when none is committed.
    package func viewFetchTranscript(
        _ sessionID: SessionID, afterSeq: UInt64, from deviceID: String, generationID: UInt64? = nil
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return AsyncStream { continuation in
                continuation.yield(.disconnected)
                continuation.finish()
            }
        }
        return await client.runtime.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }

    /// The host's diff for one session on the committed client; `.notConnected` when none is committed or the
    /// generation was replaced while the diff was in flight.
    package func viewFetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration
    ) async -> PeerDiffResult {
        guard let client = currentCommittedClient() else { return .notConnected }
        let generationID = client.generationID
        let result = await client.runtime.fetchDiff(sessionID, on: deviceID, timeout: timeout)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return .notConnected }
        return result
    }
}
