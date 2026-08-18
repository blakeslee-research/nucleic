import HydrangeaProtocol
import HydrangeaContinuity

/// The host-owned dispatch capability: inbound execution, project creation, advertised policy,
/// and the injected parked-work store. There are deliberately no protocol defaults.
public protocol HydrangeaDispatchDelegate: Sendable {
    /// Run an acknowledged mesh dispatch. The required request ID is the idempotency key, and
    /// every refusal is returned as a `WireChatStarted` value rather than thrown past the wire.
    func runDispatchedChat(
        _ request: StartChatRequest,
        requestID: String
    ) async -> WireChatStarted

    /// Reserved dispatch project creation boundary. Phase 6 does not reroute the existing
    /// undiscriminated inbound create-project frame away from host control.
    func createProject(
        _ request: WireCreateProjectRequest
    ) async throws -> WireProjectCreated

    /// Batch-shaped capability card. Acceptance policy travels on this value; the node never
    /// reads host settings ambiently.
    func presenceCard() async -> RunnerPresence

    /// Required injection boundary for parked dispatch persistence.
    var dispatchStore: any MeshDispatchPersisting { get }

    /// Sessions the host presently allows the node to rebalance. App-only eligibility remains
    /// behind this batch boundary; the node owns cooldown, in-flight suppression and placement.
    func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate]

    /// Post-transfer bookkeeping. `ackPending` means the session committed at the destination
    /// and therefore moved even though its final acknowledgement still needs recovery.
    func didRebalanceSession(
        _ id: SessionID,
        to hostID: String,
        ackPending: Bool
    ) async
}
