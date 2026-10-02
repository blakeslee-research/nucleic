import HydrangeaProtocol
import HydrangeaContinuity

/// The host-observed placement facts the node cannot see for itself, snapshotted once per ranking
/// pass (slice-3 §3.1). Projection readiness and the peer's *Welcome* materialization bit live on
/// the host's connection table, and the folded applied-pin proof lives in the host's head cache;
/// the node joins all three onto its own presence cards before it ranks.
public struct HydrangeaPlacementFacts: Sendable, Equatable {
    /// Hosts whose unified projection is ready. A nonnil set is authoritative — a peer absent from
    /// it is ineligible in every tier. `nil` means this host does not observe projection readiness
    /// at all, and every peer keeps the pre-slice-3 "ready" treatment.
    public let readyHostIDs: Set<String>?
    /// Hosts whose Welcome advertised `WireCapabilities.canMaterializeProjects`. This is the
    /// receive-direction *build* capability, distinct from the sender-side presence card, which
    /// carries live readiness (HYDRANGEA_MATERIALIZATION §4.3).
    public let materializeCapableHostIDs: Set<String>
    /// The last folded applied-pin proof per host for the pin this pass is ranking. An absent host
    /// is `.unknown`, which §3.2 lets become a materializer but never a pinned holder.
    public let heldPinnedStateByHost: [String: MeshDispatchScorer.HeldPinnedState]
    /// Hosts this origin may seal the pin's project keys to for this dispatch (§5.1): paired Macs
    /// the user consented to and paired runners, whose sealing key is known, and which advertise no
    /// custody of their own. Stands in for custody in the materializer tier only.
    public let keySupplyHostIDs: Set<String>
    /// How much of the pin's content each host already holds in its shard store, from the same
    /// heads replies the applied-pin proof is folded from. An absent host is `.unknown`. Orders the
    /// materializer tier ahead of load (``MeshDispatchScorer/ShardResidency``).
    public let shardResidencyByHost: [String: MeshDispatchScorer.ShardResidency]

    public init(
        readyHostIDs: Set<String>? = nil,
        materializeCapableHostIDs: Set<String> = [],
        heldPinnedStateByHost: [String: MeshDispatchScorer.HeldPinnedState] = [:],
        keySupplyHostIDs: Set<String> = [],
        shardResidencyByHost: [String: MeshDispatchScorer.ShardResidency] = [:]
    ) {
        self.readyHostIDs = readyHostIDs
        self.materializeCapableHostIDs = materializeCapableHostIDs
        self.heldPinnedStateByHost = heldPinnedStateByHost
        self.keySupplyHostIDs = keySupplyHostIDs
        self.shardResidencyByHost = shardResidencyByHost
    }

    /// A host that observes none of these: readiness is unconstrained, nobody advertises the
    /// Welcome bit, no applied proof or shard residency has been folded, and no key is offered to
    /// anyone.
    public static let unobserved = HydrangeaPlacementFacts()
}

/// The outcome of rerunning the §4.1 capture barrier for an already-parked dispatch. A parked pin
/// is not immortal authority: every unassigned drain attempt recaptures before it ranks again.
public enum HydrangeaDispatchRecapture: Sendable, Equatable {
    /// Use this freshly pinned request in place of the parked one. A dispatch with no
    /// materialization claim returns its own value unchanged, which is the legacy route.
    case recaptured(HydrangeaChatDispatch)
    /// The project is busy or mutating. Stay parked and retry; never route with a stale pin.
    case retryLater
    /// The project was removed, archived, or excluded by content policy. Terminal parked failure.
    case terminal(reason: String)
}

/// The host-owned dispatch capability: inbound execution, project creation, advertised policy,
/// and the injected parked-work store. There are deliberately no protocol defaults.
public protocol HydrangeaDispatchDelegate: Sendable {
    /// Run an acknowledged mesh dispatch. The required request ID is the idempotency key, and
    /// every refusal is returned as a `WireChatStarted` value rather than thrown past the wire.
    /// `sourceDeviceID` is the *authenticated* sending device from the connection, never the
    /// self-asserted `hydrangeaOriginDeviceID` on the payload; idempotency keys from it.
    func runDispatchedChat(
        _ request: StartChatRequest,
        requestID: String,
        from sourceDeviceID: String
    ) async -> WireChatStarted

    /// Reproduce a project from pinned Hydrangea content. Only a request carrying
    /// `WireCreateProjectRequest.materialize` reaches here; a plain URL clone stays on host
    /// control. `sourceDeviceID` is the authenticated sending device and the payload cannot
    /// override it.
    func materializeProject(
        _ request: WireCreateProjectRequest,
        from sourceDeviceID: String
    ) async throws -> WireProjectCreated

    /// Live receive-direction gate, checked again at the node ingress immediately before it
    /// forwards a materialization. Unlike a cached Welcome/presence bit, this closes in-process
    /// before a key landing, revocation, leave, or reset reaches its first suspension point.
    func canMaterializeProjectsNow() async -> Bool

    /// Host-observed placement facts for `pin`, taken once per ranking pass. Scoring itself stays
    /// synchronous and pure; this is the one asynchronous join in front of it.
    func placementFacts(
        pin: HydrangeaMaterializationPin?
    ) async -> HydrangeaPlacementFacts

    /// Seal the pin's project keys to `hostID` for one materialization request (§5.1), bound to
    /// `acquisitionRequestID`. Called only for a host that `placementFacts` put in
    /// `keySupplyHostIDs`; the host re-checks consent and custody and returns `[]` when it no
    /// longer may, in which case the destination fails and the node re-places the chat.
    func sealProjectKeys(
        for pin: HydrangeaMaterializationPin,
        to hostID: String,
        acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey]

    /// Rerun the §4.1 origin capture barrier for a parked dispatch before any new ranking. The
    /// node never re-derives a pin itself, and never reranks a parked row without this call.
    func recaptureForDispatch(
        _ chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchRecapture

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

public extension HydrangeaDispatchDelegate {
    /// Embedders that do not own a separate admission switch use their live presence card as the
    /// capability authority. AppStore overrides this with its synchronous quarantine/lease gate.
    func canMaterializeProjectsNow() async -> Bool {
        (await presenceCard()).canMaterializeProjects
    }

    /// Embedders that never deliver keys (every one but AppStore) also never report a key-supply
    /// host, so this is unreachable for them.
    func sealProjectKeys(
        for pin: HydrangeaMaterializationPin,
        to hostID: String,
        acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey] {
        []
    }
}
