import Foundation
// The portable `Logger` stand-in on platforms without `os`.
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTransfer

#if canImport(os)
import os
#endif

/// Shared vocabulary between the accepting host (`ConnectionHandler`) and the joining client
/// (`PeerClient`) for the Mac-pairing ceremony.
public enum MeshPairing {
    /// The exact `WireError.message` the host seals when its user declines a Mac pairing. The
    /// joining side matches on it to tell a real decline apart from a pre-session transport
    /// close (which can't be sealed and looks like a generic "handshake closed").
    public static let declinedMessage = "pairing declined on the host"
    /// The `WireError.message` (code `unauthorized`) a host seals for a hello from a device it
    /// holds as a guest without a grant: one introduced by a member that predates guests, which
    /// waits until a Mac confirms it (tenancy plan §3.5.7).
    public static let guestAwaitingConfirmationMessage = "guest awaiting confirmation"
    /// How long the dialing side waits for a peer to answer the handshake + hello before giving
    /// up on an endpoint, so a silent host (a stale port now owned by another service) can't
    /// wedge the manage loop forever — the only stage `SyncClient` has no deadline for.
    public static let handshakeTimeout = PeerConnectionCandidatePlanner.Deadlines.standard
        .reconnectHandshake
    /// The pairing-side deadline. Longer than `handshakeTimeout` because pairing additionally
    /// waits on the accepting Mac's user to answer the confirm dialog (its own 120 s fail-closed
    /// timeout) — this backstops only a peer that accepts TCP but never speaks the protocol.
    public static let pairTimeout = PeerConnectionCandidatePlanner.Deadlines.standard.pairHandshake
    /// The whole joining ceremony cannot outlive the accepting node's fixed approval window.
    public static let ceremonyTimeout = PeerConnectionCandidatePlanner.Deadlines.standard
        .pairCeremony
}

/// Why a Mac↔Mac pairing attempt failed, in words the pairing sheet can show.
public enum PeerPairError: Error, LocalizedError, Equatable {
    /// The pasted text isn't a `nucleic://pair` code.
    case invalidCode
    /// The code names only transports this build can't dial (e.g. relay before P2 deploys).
    case unsupportedTransport
    /// The code carries no dialable connection hint at all.
    case noEndpoints
    /// Every hinted endpoint failed to connect or complete the handshake. A wrong or expired
    /// code fails the Noise handshake *silently* (the host can't seal an error pre-session),
    /// so this is also what an expired pairing window looks like.
    case unreachable
    /// An authenticated candidate reported that the host is still deciding another request.
    case hostStillDeciding
    /// The accepting node's fixed approval window elapsed before any candidate completed.
    case pairingWindowExpired
    /// The other Mac rejected the pairing (its user declined, or the build channels clash).
    case declined(String)
    /// The pasted code is this Mac's own pairing code.
    case selfPairing
    /// This Mac's mesh isn't running (remote access is off).
    case meshOffline
    /// Authenticated handshake metadata disagreed with the signing-key pin in the pairing code.
    case signingKeyMismatch
    /// Pairing asked for guest grants, and the host's `Welcome` did not advertise
    /// `canHoldGuests`: a build that predates guests would hold this device as a member. Nothing
    /// was stored on this side.
    case hostCannotHoldGuests

    public var errorDescription: String? {
        switch self {
        case .invalidCode:
            "That isn't a Nucleic pairing code."
        case .unsupportedTransport:
            "This pairing code needs a connection method this build doesn't support yet."
        case .noEndpoints:
            "This pairing code has no connection details. Make sure remote access is on for the other Mac."
        case .unreachable:
            "Couldn't reach the other Mac. Check it's reachable and its pairing window is still open."
        case .hostStillDeciding:
            "The other Mac is still deciding about a pairing request. Wait for it to finish, then try again."
        case .pairingWindowExpired:
            "The other Mac's pairing window expired. Create a new pairing code and try again."
        case .declined(let reason):
            reason
        case .selfPairing:
            "That's this Mac's own pairing code — paste it on the other Mac instead."
        case .meshOffline:
            "Turn on remote access first."
        case .signingKeyMismatch:
            "The other Mac's rendezvous signing key changed during pairing. Create a new pairing code."
        case .hostCannotHoldGuests:
            "The other device's build does not support guests. Update it, then pair again."
        }
    }
}

/// Lock-backed handoff from `pair(with:)`'s synchronous cancellation handler to the current
/// temporary connection.
private final class PeerPairingClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var client: SyncClient?

    func install(_ client: SyncClient) {
        lock.withLock { self.client = client }
    }

    func clear(_ client: SyncClient) {
        lock.withLock {
            if self.client === client { self.client = nil }
        }
    }

    func disconnectCurrent() {
        let client = lock.withLock { self.client }
        guard let client else { return }
        Task { await client.disconnect() }
    }
}

/// The Mac-side mesh dialer (mesh P4): keeps an outbound connection to every paired sibling
/// Mac, using the same platform-neutral `SyncClient` the iPhone uses — this Mac is a host to
/// its phones *and* a `.control`-scope client of its peer Macs, over the one wire protocol.
///
/// Peers live in the same `PairedDeviceStore` the host side pins inbound devices into: a
/// record with a kind that can own sessions plus `canHost` is dialable (the pinned static key
/// is the IK target; `addresses` say where). Pairing is symmetric — `pair(with:)` pins the
/// remote Mac here, and the remote Mac pins this one via the ordinary hello path — so one
/// pasted code makes both directions dialable, which session transfer (P5) relies on.
public actor PeerClient {
    public struct Config: Sendable {
        /// This Mac's device id on peers — its `HostID` (SHA-256 hex of the static key), so
        /// records about this Mac are keyed identically everywhere.
        public var deviceID: String
        public var deviceLabel: String
        public var releaseChannel: ReleaseChannel?
        /// This device's own mesh kind, advertised in the `Hello.deviceKind` it sends when
        /// dialing sibling peers — `.mac` for a Mac, `.cloud` for a runner
        /// (docs/HYDRANGEA_RUNNER.md §3). Defaults to `.mac` so every existing caller is
        /// unchanged; a peer pins this device with the kind it claims here.
        public var selfKind: PeerKind
        /// This device's intelligence-worker profile (HYDRANGEA_RUNNER §5), advertised as
        /// `canProvideIntelligence` + `intelligenceProfile` on every dial when non-nil — how a
        /// Mac offers its Apple Foundation Models to a runner peer's mesh AFM queue. Nil (the
        /// default) never advertises.
        public var intelligenceProfile: IntelligenceWorkerProfile?
        /// Reconnect backoff ceiling. The wait doubles per consecutive failed cycle from 1.5 s, with
        /// ±20% jitter, up to this (`PeerRedialDamping`).
        public var maxReconnectDelay: Duration
        /// How long a peer with no known addresses waits before re-checking the store.
        public var idleRecheckDelay: Duration
        /// How long a dropped peer's last-known sessions and dashboard stay on its presence entry
        /// (marked `connected == false`) while this client redials, before they are cleared. A
        /// reconnect inside the window replaces them with the fresh snapshot, so a viewer never
        /// sees the peer's chats vanish across a brief transport drop. Does not touch the backoff.
        public var disconnectRetention: Duration
        /// Whether relay sessions attempt the direct-path upgrade (Hydrangea direct, SYNC
        /// §3.3). Defaults to the platform + kill-switch truth; tests can force it off.
        public var directEnabled: Bool
        /// Whether this device mirrors Hydrangea shards (HYDRANGEA_SHARDING §5.1) — true for Macs
        /// and runners (mandatory, D17); the field exists so a test/minimal client can stand
        /// down.
        public var mirrorsHydrangea: Bool
        /// D4: pinned always-on member (runners default true; a user may pin a Mac).
        public var alwaysOn: Bool
        /// The wire dialect this device *offers* on a dial (§7.2). It is the emit side only —
        /// both dialects are always decodable — and it stays at `defaultOutboundVersion` until
        /// the §7.4 step-3 fleet gate raises it. A dial that offers better than v1 falls back to
        /// v1 once per endpoint, so raising it cannot strand this device on an older peer.
        public var outboundProtocolVersion: Int
        /// Owner-scoped Relay revocation; nil when this host has no Relay access.
        public var revokeRelayMembership: (@Sendable (String) async -> Void)?
        /// Whether a dial advertises `WireClientCapabilities.canHoldGuests`. Always true in
        /// production; a stored property rather than an init parameter so a test can stand in for
        /// a build that predates guests.
        public var advertisesCanHoldGuests: Bool = true
        /// Whether a dial advertises `WireClientCapabilities.canEnforceGuests` (tenancy plan §7.1, owner decision s).
        /// True in production, where this build enforces the guest rules at every serving site; `HydrangeaNode` sets it,
        /// and a test stands in for a build that holds guests without enforcing them (1042). `package`, not SDK surface.
        package var advertisesCanEnforceGuests: Bool = true
        /// Whether a dial advertises `WireClientCapabilities.canHoldVaultEntries` (credential vault plan §6.1). False by
        /// default; the node sets it exactly when its vault replicator runs. A stored property like
        /// `advertisesCanHoldGuests`. `package`, not SDK surface, like `advertisesCanEnforceGuests`.
        package var advertisesCanHoldVaultEntries: Bool = false
        /// Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3): whether this client bridges a
        /// relay session through another Mac when the punch fails, and serves as the onward leg
        /// for its own host's forwarding. Defaults to the bridging switch (which also follows the
        /// direct-path kill switch); the node sets it from its configuration.
        public var bridgeEnabled: Bool = BridgePathSetting.enabled()
        /// Whether a relay session tries the STUN punch before a bridge. True in production; a
        /// test turns it off to exercise the bridge alone (a punch on loopback always wins).
        package var punchEnabled: Bool = true
        /// When the session-long upgrade driver retries. Production uses the default; a test
        /// shortens it so a slow first attempt under load does not sit out a 60 s backoff.
        package var directRetrySchedule = DirectRetrySchedule()

        public init(
            deviceID: String, deviceLabel: String, releaseChannel: ReleaseChannel? = nil,
            selfKind: PeerKind = .mac,
            intelligenceProfile: IntelligenceWorkerProfile? = nil,
            maxReconnectDelay: Duration = .seconds(30),
            idleRecheckDelay: Duration = .seconds(30),
            disconnectRetention: Duration = .seconds(15),
            directEnabled: Bool = DirectPathSetting.platformSupported && DirectPathSetting.enabled(),
            mirrorsHydrangea: Bool = true,
            alwaysOn: Bool = false,
            outboundProtocolVersion: Int = SyncProtocol.defaultOutboundVersion,
            revokeRelayMembership: (@Sendable (String) async -> Void)? = nil
        ) {
            self.deviceID = deviceID
            self.deviceLabel = deviceLabel
            self.releaseChannel = releaseChannel
            self.selfKind = selfKind
            self.intelligenceProfile = intelligenceProfile
            self.maxReconnectDelay = maxReconnectDelay
            self.idleRecheckDelay = idleRecheckDelay
            self.disconnectRetention = disconnectRetention
            self.directEnabled = directEnabled
            self.mirrorsHydrangea = mirrorsHydrangea
            self.alwaysOn = alwaysOn
            self.revokeRelayMembership = revokeRelayMembership
            precondition(
                SyncProtocol.supports(outboundProtocolVersion),
                "unsupported outbound sync protocol version")
            self.outboundProtocolVersion = outboundProtocolVersion
        }

        /// The `WireClientCapabilities` every dial advertises (pair + reconnect share it).
        var clientCaps: WireClientCapabilities {
            clientCaps(hydrangeaStorage: nil)
        }

        func clientCaps(
            hydrangeaStorage: WireHydrangeaStoragePresence?
        ) -> WireClientCapabilities {
            WireClientCapabilities(
                mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true,
                canProvideIntelligence: intelligenceProfile != nil,
                intelligenceProfile: intelligenceProfile,
                canCast: true,
                canDirectConnect: directEnabled,
                // Hydrangea replication (HYDRANGEA_SHARDING §5.1): Macs + runners mirror; alwaysOn
                // marks pinned members (runners default true — D4).
                canMirrorHydrangea: mirrorsHydrangea,
                alwaysOn: alwaysOn,
                hydrangeaStorage: hydrangeaStorage,
                // Fleet-gate evidence (SDK design §7.1.1, §7.4 step 5). A Mac links
                // `HydrangeaCore`, so it genuinely can open a v2-sealed blob and says so. This
                // gates no verb and does not raise the floor — it only lets the owner see, per
                // device, whether raising it later would strand anyone. `maxDecodableWireDialect`
                // is left at its default (`SyncProtocol.version`), which is the honest answer for
                // whatever protocol build this binary links.
                canOpenSealedV2: true,
                // Same kind of fact, same reason to state it here: a Mac/cloud build links the
                // retained-root machinery, so it genuinely can honor a pinned restore root and
                // says so. Protocol-only clients (iOS, `nucleic-smoke`) construct their own
                // `WireClientCapabilities` and keep the honest-false memberwise default.
                canRestoreHydrangeaRetainedRootsV1: true,
                canServeTreeApprovals: true,
                canRouteAppMessages: true,
                canServeUnifiedProjection: true,
                canReadHydrangeaWriterHeads: true,
                // Remote panels (docs/REMOTE_LIVE_VIEWS.md): this Mac opens views on its peers.
                canReceiveLiveViews: true,
                // A4 step markers: this build's `AgentEvent.Kind` decodes `stepStarted` /
                // `stepCompleted`, so the host need not downconvert them to `raw` for us.
                canReceiveStepEvents: true,
                // C3 §3.3: this build decodes the `trace` stream kind, and the node that dials
                // through this client routes every `trace` head into its `hydrangea-trace/` root
                // (never the main root's `heads.json`), so peers may send us trace heads.
                canServeHydrangeaTrace: true,
                // `fetchHydrangeaHeadsReply` reassembles a paged heads reply, so a host may send
                // a snapshot over the frame cap in pages instead of answering it with an empty
                // reply, as it does a client that cannot page.
                canPageHydrangeaHeads: true,
                // `completingRetention` finishes a bounded head's retained roots from the
                // `org.hydrangea.retention.roots` view, so a host may state the full count and
                // digest beside the tail.
                canPageHydrangeaRetentionRoots: true,
                // `fetchHydrangeaHeadsReply` sends the digest of the heads it last received per
                // project and keeps a project the host marks unchanged only once it re-verifies.
                canDigestHydrangeaHeads: true,
                // This build's `CBORDecoder` reads a byte string into any `Data`, so a host may
                // send our lane ops and shard blobs at one byte per byte instead of ~1.9.
                canReceiveByteStrings: true,
                // Tenancy plan §3.5: this build applies the guest roster rules (pins a gossiped
                // guest at its grant's floor, ignores a guest's roster, filters its own pushes per
                // recipient), so a host may push guest members to it.
                canHoldGuests: advertisesCanHoldGuests,
                // T3 (tenancy plan §7.1): this build also enforces the guest rules at every
                // serving site, which is what a host now requires before it names a guest to us.
                canEnforceGuests: advertisesCanEnforceGuests,
                // Vault plan §6.1: this node holds and replicates vault entries, so a host may send it vault kinds.
                canHoldVaultEntries: advertisesCanHoldVaultEntries)
        }
    }

    /// One mesh-cast delivery from a peer (mesh casting): a live batch, or one catch-up batch.
    /// Both route into the app's single ingest path (`AppStore.ingestPeerCasts`), which dedups
    /// on the cast identity and re-broadcasts only fresh rows.
    public enum PeerCastEvent: Sendable {
        case live([WireCast])
        case catchUp(CastCatchUp)
    }

    /// One peer Mac as the UI sees it: the stored record plus live connection truth.
    public struct PeerPresence: Sendable, Equatable, Identifiable {
        public var id: String { deviceID }
        public let deviceID: String
        public var label: String
        public var kind: PeerKind
        public var connected: Bool
        /// Which method the live connection went over (nil while disconnected).
        public var transport: SyncTransportHint?
        /// What the peer granted us in its welcome (nil until first connect).
        public var grantedScope: DeviceScope?
        /// The peer's own mesh peer list, when it advertises `canListPeers`.
        public var remotePeers: [PeerSummary]
        /// The peer Mac's live session list (mesh session sync): its sidebar's sessions, mirrored
        /// here so this Mac can render the union. Seeded from the peer's `.sessionList` and kept
        /// current by its `.sessionUpdated` broadcasts; held for `Config.disconnectRetention` after
        /// the connection drops (marked `connected == false`), then cleared, so a Mac that leaves
        /// the mesh takes its sessions with it.
        public var sessions: [WireSessionSummary]
        /// The peer Mac's dashboard projection (mesh session sync) — its Home counts / projects /
        /// to-dos / activity, so this Mac can fold them into a union "stats" view. `nil` until the
        /// peer's `.dashboard` arrives; cleared with `sessions` after a disconnect.
        public var dashboard: DashboardSnapshot?
        public var appFacets: [String: JSONValue]?
        /// Whether this peer can receive a session transfer (mesh P5) — the "Move to <Mac>"
        /// picker filters on it. Learned from the peer's welcome capabilities.
        public var canReceiveSessionTransfer: Bool
        /// Whether this peer acknowledges mesh-dispatched chats (`startChat` + requestID →
        /// `chatStarted`) — the Mesh-candidacy gate. Learned from the welcome.
        public var canAcknowledgeDispatch: Bool
        /// Whether this peer will move one of *its* sessions on our request
        /// (`ClientMsg.requestSessionTransfer`) — what makes "Transfer…" appear on a chat this Mac
        /// doesn't own. Learned from the welcome.
        public var canTransferOnRequest: Bool
        /// Whether this peer answers `ClientMsg.startChatDirect` — the verb this Mac's composer
        /// uses to start a chat in one of *this peer's* projects and get the created session's id
        /// back, so the send can reveal it. Learned from the welcome; a peer that predates it
        /// falls back to the silent legacy `startChat`.
        public var canStartChatDirect: Bool
        /// Whether this owner can route a direct start back onto the authenticated requester —
        /// the remote-project composer's explicit “Here” destination.
        public var canStartChatOnRequestingDevice: Bool
        /// Whether this peer answers `ClientMsg.resolveProcessStall` — what lets a viewer press
        /// Kill / Keep waiting on a hung-command card in one of *this peer's* chats instead of
        /// reading an alert it can't answer. Learned from the welcome; a peer that predates it
        /// shows the card without its buttons rather than offering a dead one.
        public var canResolveProcessStall: Bool
        public var canSkipToolCall: Bool
        public var canRevertSession: Bool
        public var canStopBackgroundWatches: Bool
        public var canReleaseLocks: Bool
        public var canServeTreeApprovals: Bool
        public var canRouteAppMessages: Bool
        public var canServeUnifiedProjection: Bool
        /// Whether this peer can *receive* a Hydrangea project materialization — the
        /// receive-direction bit, learned from the welcome and deliberately distinct from the
        /// send-direction `RunnerPresence.canMaterializeProjects` on its presence card. A peer
        /// that predates the capability advertises nothing and stays `false`, which keeps it out
        /// of the materializer tier entirely.
        public var canMaterializeProjects: Bool
        /// Whether this peer routes the Intelligence rail itself and answers
        /// `ClientMsg.setSessionIntelligence`. When it does, moving the rail on one of this peer's
        /// chats names the stop, and the owner records it where every viewer reads it. A peer that
        /// predates this capability, or has routing off, gets the concrete model/effort pair instead.
        public var canRouteIntelligence: Bool
        /// The peer's current Hydrangea storage posture, learned from Welcome or a live update.
        public var hydrangeaStorage: WireHydrangeaStoragePresence?
        public var lastError: String?
        /// Why the last redial failed, while this peer is unreachable (nil while connected, and for a
        /// peer whose first dial has not failed yet). Cleared when a session is established.
        public var dialFailure: PeerDialFailure?
        /// The latest direct-upgrade attempt on the current relay session (SYNC §3.3): why the
        /// session is still on the relay, or which kind of path it went direct over. Cleared
        /// when a new session comes up; nil for sessions that never tried (LAN, Tailnet).
        public var directOutcome: DirectAttemptOutcome?
        /// Whether the peer's `.sessionList` has arrived on the current connection. False when a
        /// connection comes up (its welcome lands before the list, so `sessions` is still empty or
        /// held over from the last connection) and on every disconnect; true once the list is
        /// applied, including an empty one. Only a received list says which sessions the peer
        /// dropped. Local only: presence is never persisted or sent.
        public var sessionListReceived: Bool
        /// T4: whether the peer's `.dashboard` has arrived on the current connection; reset wherever
        /// `sessionListReceived` is. The list is requested before the dashboard, so between the two
        /// replies `sessionListReceived` is true while `dashboard` is still the last connection's.
        /// Not in the public init: local, never sent.
        package var dashboardReceived: Bool = false
        /// T4: the peer's welcome advertised `canSyncTranscripts`, so transcript fetches are served.
        /// Not in the public init: local, never sent.
        package var canSyncTranscripts: Bool = false

        public init(
            deviceID: String, label: String, kind: PeerKind = .mac,
            connected: Bool = false, transport: SyncTransportHint? = nil,
            grantedScope: DeviceScope? = nil, remotePeers: [PeerSummary] = [],
            sessions: [WireSessionSummary] = [], dashboard: DashboardSnapshot? = nil,
            appFacets: [String: JSONValue]? = nil,
            canReceiveSessionTransfer: Bool = false,
            canAcknowledgeDispatch: Bool = false,
            canTransferOnRequest: Bool = false,
            canStartChatDirect: Bool = false,
            canStartChatOnRequestingDevice: Bool = false,
            canResolveProcessStall: Bool = false,
            canSkipToolCall: Bool = false,
            canRevertSession: Bool = false,
            canStopBackgroundWatches: Bool = false,
            canReleaseLocks: Bool = false,
            canServeTreeApprovals: Bool = false,
            canRouteAppMessages: Bool = false,
            canServeUnifiedProjection: Bool = false,
            canMaterializeProjects: Bool = false,
            canRouteIntelligence: Bool = false,
            hydrangeaStorage: WireHydrangeaStoragePresence? = nil,
            lastError: String? = nil,
            dialFailure: PeerDialFailure? = nil,
            directOutcome: DirectAttemptOutcome? = nil,
            sessionListReceived: Bool = false
        ) {
            self.deviceID = deviceID
            self.label = label
            self.kind = kind
            self.connected = connected
            self.transport = transport
            self.grantedScope = grantedScope
            self.remotePeers = remotePeers
            self.sessions = sessions
            self.dashboard = dashboard
            self.appFacets = appFacets
            self.canReceiveSessionTransfer = canReceiveSessionTransfer
            self.canAcknowledgeDispatch = canAcknowledgeDispatch
            self.canTransferOnRequest = canTransferOnRequest
            self.canStartChatDirect = canStartChatDirect
            self.canStartChatOnRequestingDevice = canStartChatOnRequestingDevice
            self.canResolveProcessStall = canResolveProcessStall
            self.canSkipToolCall = canSkipToolCall
            self.canRevertSession = canRevertSession
            self.canStopBackgroundWatches = canStopBackgroundWatches
            self.canReleaseLocks = canReleaseLocks
            self.canServeTreeApprovals = canServeTreeApprovals
            self.canRouteAppMessages = canRouteAppMessages
            self.canServeUnifiedProjection = canServeUnifiedProjection
            self.canMaterializeProjects = canMaterializeProjects
            self.canRouteIntelligence = canRouteIntelligence
            self.hydrangeaStorage = hydrangeaStorage
            self.lastError = lastError
            self.dialFailure = dialFailure
            self.directOutcome = directOutcome
            self.sessionListReceived = sessionListReceived
        }
    }

    /// One update in an open remote session's live stream (mesh session sync) — the wire events a
    /// viewer needs to render + interact with a peer Mac's chat, as they arrive over its connection.
    public enum RemoteSessionUpdate: Sendable {
        /// The initial tail-window snapshot (transcript + pending approvals) on subscribe.
        case snapshot(SessionSnapshot)
        /// Newer transcript events.
        case events([AgentEvent])
        /// A new approval request in this session.
        case approvalRequested(ApprovalRequest)
        /// An approval was resolved (anywhere).
        case approvalResolved(ApprovalResolved)
        /// The owner's current collapsed Bash summary lines for this session (mesh session sync) —
        /// the viewer drops each onto its matching card, resolving the loading placeholder.
        case toolSummaries([ToolSummaryLine])
        /// The owner reverted (undid) the chat — the transcript was truncated to `throughSeq`, so
        /// the viewer drops every event past it (the one update that *shrinks* the transcript).
        case reverted(throughSeq: UInt64)
        /// The peer Mac dropped — the open remote session is no longer live.
        case disconnected
    }

    /// Re-export of the protocol layer's ``TranscriptFetchUpdate`` (§5.5 moved the declaration
    /// there so `HydrangeaMirror` need not depend on this module). Kept so the 25 call sites
    /// across 13 files keep their `PeerClient.TranscriptFetchUpdate` spelling.
    public typealias TranscriptFetchUpdate = HydrangeaProtocol.TranscriptFetchUpdate

    private let identity: DeviceIdentity
    private let store: any PairedDeviceStore
    private let dialer: any PeerDialer
    /// Multi-source discovery resolves current direct endpoints by static-key fingerprint, so
    /// `manage` can prefer them over persisted hints gone stale on relaunch or another subnet.
    /// Results are untrusted routing hints: only the existing Noise-complete paths may pin a peer
    /// or persist its peer-asserted Hello/Welcome/addressUpdate addresses.
    private let discovery: (any PeerDiscovery)?
    /// The contextual rendezvous source also lives inside `discovery`'s aggregator. Keeping its
    /// handle lets each pairing/reconnect install the Relay admission + authenticated signing pin
    /// immediately before the aggregate query.
    private let rendezvousDiscovery: HydrangeaRendezvousDiscovery?
    /// Shared pairing/reconnect ordering policy and its injectable per-candidate deadlines.
    private let candidatePlanner: PeerConnectionCandidatePlanner
    private let config: Config
    private let storageAdvertisement: @Sendable () async -> WireHydrangeaStoragePresence?

    private var running = false
    private var localAddresses: PeerAddresses?
    private var loops: [String: Task<Void, Never>] = [:]
    /// A LAN endpoint proven while the peer stayed live over Relay. Its next manage pass tries
    /// this endpoint first, then falls straight back to Relay if the authenticated LAN dial fails.
    private var promotedLANEndpoints: [String: PeerEndpoint] = [:]
    /// Avoid repeatedly probing an endpoint that accepted TCP but failed the full Noise session.
    /// One Relay pass consumes the suppression and proceeds directly to STUN.
    private var skipLANOptimization: Set<String> = []
    private var liveClients: [String: SyncClient] = [:]
    // Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3), per live connection to a peer that
    // advertises `canBridge`: the streams this client opens through that peer, the replies to
    // offers this client made to it, and the relay-session mux when the connection rides one.
    private var bridgeTables: [String: BridgeStreamTable] = [:]
    private var bridgeOfferBoxes: [String: BridgeOfferReplyBox] = [:]
    private var sessionMuxes: [String: MultipathFrameChannel] = [:]
    /// The session-long upgrade driver's trigger per relay session: poked when a bridge
    /// candidate appears, so a session waiting out its backoff tries the bridge now.
    private var directTriggers: [String: DirectUpgradeTrigger] = [:]
    /// Sub-second heartbeat sampling (platform plan B4); nil, the default, sends nothing extra.
    private var pathHeartbeat: PathHeartbeatConfig?
    private var peerCapabilities: [String: WireCapabilities] = [:]
    private var presence: [String: PeerPresence] = [:]
    private var emit: AsyncStream<[PeerPresence]>.Continuation?
    /// Active session-transfer reply sinks (mesh P5), keyed by destination deviceID. A transfer
    /// coordinator drives a `PeerClientTransferChannel` whose replies flow through here.
    private var transferSinks: [String: AsyncStream<TransferReply>.Continuation] = [:]
    private struct SessionSubscriptionKey: Hashable {
        let deviceID: String
        let sessionID: SessionID
    }
    private var openSessionSubs:
        [SessionSubscriptionKey: AsyncStream<RemoteSessionUpdate>.Continuation] = [:]
    /// In-flight full-transcript fetches (mesh sync), keyed by `requestID` — the coordinator runs
    /// several concurrently (one per session it's backfilling), and a holder could even serve the
    /// same session to two callers at different cursors, so replies are correlated by request id,
    /// not by session. Each entry remembers its `deviceID` so a peer's disconnect can fail all of
    /// its open fetches at once.
    private var fetchSinks: [String: (deviceID: String,
                                      continuation: AsyncStream<TranscriptFetchUpdate>.Continuation)] = [:]
    /// In-flight Hydrangea head fetches (HYDRANGEA_SHARDING §8.1-8.2), keyed by requestID — one
    /// idempotent `hydrangeaHeads` reply settles each. Callers asking for the same peer and scope
    /// meanwhile join the fetch (`waiters`, keyed by a per-caller id) rather than send their own:
    /// a host serves one heads stream per scope per connection, so a second request would
    /// supersede the first one's stream.
    private var hydrangeaHeadSinks: [String: (deviceID: String,
        waiters: [Int: CheckedContinuation<HydrangeaHeadsReply?, Never>])] = [:]
    /// The fetch each waiting caller joined, by caller id (for that caller's cancellation).
    private var hydrangeaHeadWaiterFetch: [Int: String] = [:]
    private var hydrangeaHeadWaiterSeq = 0
    /// The deadline watcher of each in-flight heads fetch, cancelled when the fetch settles.
    private var hydrangeaHeadWatchers: [String: Task<Void, Never>] = [:]
    /// The wire dialect each live connection negotiated, which sizes a paged reply's pages.
    private var peerWireDialects: [String: HydrangeaWireDialect] = [:]
    /// The pages of a paged heads reply received so far, keyed by requestID (only while a fetch
    /// is in flight). Nothing in here reaches the caller until the last page lands: a drop, a
    /// refusal or a stall discards it with the sink.
    private var hydrangeaHeadAssemblies: [String: HydrangeaHeadsAssembly] = [:]
    /// How long a heads fetch may go without its reply or next page before it settles as nil
    /// (an unreachable holder). Pages arrive back to back, so a minute of silence on a live
    /// connection means the reply is not coming, and nothing else ends the wait: pings keep the
    /// connection up, and `reconcile` awaits the fetch without a deadline of its own.
    static let hydrangeaHeadsPageDeadline: Duration = .seconds(60)
    /// In-flight Hydrangea blob (manifest/shard) fetches, keyed by requestID. Every id answers
    /// individually (data or notHeld), so a collector settles when its last id is accounted
    /// for; shard collectors ack each received frame (the §8.3 window's client half).
    private struct HydrangeaBlobCollector {
        let deviceID: String
        let acksShards: Bool
        var remaining: Set<String>
        var blobs: [String: Data] = [:]
        let continuation: CheckedContinuation<[String: Data], Never>
    }
    private var hydrangeaBlobSinks: [String: HydrangeaBlobCollector] = [:]
    /// In-flight remote lock requests (HYDRANGEA_SHARDING §17.5), keyed by requestID. Acquire may
    /// answer twice (`queued`, then final); release answers once (`released`/`refused`). Entries
    /// remember their deviceID so a peer's disconnect fails them closed.
    private struct HydrangeaLockSink {
        let deviceID: String
        let onQueued: @Sendable () -> Void
        let continuation: CheckedContinuation<HydrangeaLockDecisionMsg.Outcome?, Never>
    }
    private var hydrangeaLockSinks: [String: HydrangeaLockSink] = [:]
    /// In-flight batched lock requests (`hydrangeaLockTryAcquire`), keyed by requestID. One
    /// decision settles one request; the entry remembers what the request named so a decision that
    /// is not its answer (another peer's, another project's, another holder's) settles nothing.
    private struct HydrangeaLockTrySink {
        let deviceID: String
        let projectUUID: UUID
        let domainRef: String
        let sessionID: String
        let timeout: Task<Void, Never>
        let continuation: CheckedContinuation<HydrangeaLockTryDecision?, Never>
    }
    private var hydrangeaLockTrySinks: [String: HydrangeaLockTrySink] = [:]
    /// How long a batched request waits for its decision. A try never parks on the authority, so a
    /// missing answer means a dead connection; the answer is then nil, never a grant.
    private var hydrangeaLockTryTimeout: Duration = .seconds(10)
    /// The lock verbs' wire order (review F2). Every lock frame (acquire, release, try) is queued
    /// here in the order the verbs were called and sent by ONE drain, each send awaited before the
    /// next, so two back-to-back calls reach the connection in call order. They used to be sent from
    /// one unstructured task each, which has no order between them: a request for a path could
    /// overtake the release of the same path that was called before it. One queue for the whole
    /// client: a send is one short hop to the connection's actor, and a connection that is gone
    /// answers `.noSession` at once, so no peer holds another's frames back for longer than that.
    private var lockSendQueue: [(client: SyncClient, message: ClientMsg)] = []
    private var lockSendDraining = false
    /// Where a peer's `hydrangeaHeadAdvanced` push lands (HYDRANGEA_SHARDING §8.2 step 1) — set by
    /// the app to route into its `HydrangeaSyncCoordinator`. Nil in tests/minimal hosts → dropped.
    private var hydrangeaHeadObserver: (@Sendable (HydrangeaHead, String) async -> Void)?
    /// Where a peer's `laneFrame`s land, with the peer's device ID (B5 M1): the node's lane
    /// follower. Nil in tests/minimal hosts → dropped.
    private var laneFrameHandler: (@Sendable (LaneFrame, String) async -> Void)?
    /// Where a roster a peer Mac gossips is merged (mesh "join"). Set by the app to route into its
    /// single merge path (`AppStore.mergeMeshRoster`), which mutates the shared store, reconciles,
    /// and re-gossips. Nil in tests/minimal hosts → a received roster is dropped.
    private var mergeRoster: (@Sendable (MeshRosterPush, String) async -> Void)?
    /// Where a grant a host returned in `Welcome.grant` lands, with the host's device ID (tenancy
    /// plan §4: the guest learns its rights). Told on a pairing welcome, after the host is pinned,
    /// and on every reconnect welcome that carries one, so a newer revision reaches it too. Nil ⇒
    /// the grant is not kept (tests, minimal hosts, and every build before the store exists).
    private var receivedGrantHandler: (@Sendable (GuestGrant, String) async -> Void)?
    /// Where a runner-pool credential a peer shares lands (HYDRANGEA_RUNNER item 4). Set by the
    /// app to route into `AppStore.mergeRunnerPoolCredential` (newest `updatedAt` wins). Nil in
    /// tests/minimal hosts → dropped.
    private var mergePoolCredential: (@Sendable (WireRunnerPoolCredential) async -> Void)?
    // Credential mesh, device side (HYDRANGEA_RUNNER §6, item 5). All nil in tests/minimal
    // hosts → no credentials offered.
    /// This device's manifest (what it can provide + its sealing key), pushed to a runner peer.
    private var credentialManifest: (@Sendable () async -> CredentialManifest?)?
    /// Seal the kinds this device holds to a runner's key, answering its `credentialNeeded`.
    /// Every field of the need is peer-supplied and this closure is told nothing about who asked,
    /// so it can only answer kinds whose audience is every paired peer.
    private var sealCredentials: (@Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?)?
    /// Seal for one **authenticated** requester: the pin-verified device ID and the kind *this*
    /// device pinned for it, neither read out of the need. Kinds restricted to one class of
    /// recipient (Hydrangea project keys) are only ever answered here. Nil in tests/minimal hosts
    /// → the identity-free responder above answers, and seals no restricted kind.
    private var authenticatedSealCredentials: (
        @Sendable (WireCredentialNeed, String, PeerKind) async -> SealedCredentialEnvelope?
    )?
    /// Land a credential a runner mirrored back (`credentialUpdate`) into this device's vault.
    private var landCredentialUpdate: (@Sendable (SealedCredentialEnvelope) async -> Void)?
    /// Land a `credentialUpdate` from one **authenticated** sender: the pin-verified device ID and
    /// the kind *this* device pinned for it, neither read out of the envelope. Kinds whose merge is
    /// keyed by the producer, or restricted to one class of producer (Hydrangea project keys), are
    /// only ever landed here. Nil in tests/minimal hosts → the identity-free lander above runs, and
    /// lands no such kind.
    private var authenticatedLandCredentialUpdate: (
        @Sendable (SealedCredentialEnvelope, String, PeerKind) async -> Void
    )?
    /// Land a mesh-wide credential deletion a peer pushes (`credentialRevoked`) — clear the
    /// local copy, record the tombstone, and propagate onward. Nil in tests/minimal hosts.
    private var landCredentialRevocation: (@Sendable ([CredentialTombstone], String) async -> Void)?
    /// Execute a delegated intelligence job a runner peer pushes (HYDRANGEA_RUNNER §5) — set
    /// by the app to render the shared template on this device's provider. Nil in tests/minimal
    /// hosts → answered with an error result so the peer falls back to heuristics immediately.
    private var intelligenceExecutor:
        (@Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult)?
    /// Where a peer's mesh casts land (mesh casting) — the app's single ingest path
    /// (`AppStore.ingestPeerCasts`: dedup on identity, re-broadcast only fresh rows). Nil in
    /// tests/minimal hosts → dropped.
    private var castHandler: (@Sendable (PeerCastEvent, String) async -> Void)?
    /// Where a peer's transcript revert/undo lands — truncate any mirror we hold for that session
    /// so a later open doesn't re-seed the reverted tail (`AppStore.applyPeerRevert`). Independent
    /// of the open-remote-session stream (which shrinks the on-screen view via `.reverted`); this
    /// converges the on-disk mirror even when the session isn't the one being viewed. Nil in
    /// tests/minimal hosts → the mirror is left for the next full refetch to overwrite.
    private var revertHandler: (@Sendable (SessionID, UInt64, UInt64?, String) async -> Void)?
    /// The cursors this device subscribes with — tips for **every origin it holds**, not just
    /// the dialed peer, so any holder tops up any origin (convergence-via-any-holder: B catches
    /// up on A's casts from C while A is offline). Nil → subscribe from zero.
    private var castCursorProvider: (@Sendable () async -> [CastCursor])?
    /// Where a peer's `chatStarted` dispatch acks land (mesh dispatch) — the app correlates by
    /// requestID. Nil in tests/minimal hosts → dropped.
    private var chatStartedHandler: (@Sendable (WireChatStarted, String) async -> Void)?
    /// Where a peer's `projectCreated` outcome lands (mesh dispatch dispatch-time cloning) — the
    /// app correlates by requestID. Nil in tests/minimal hosts → dropped.
    private var projectCreatedHandler: (@Sendable (WireProjectCreated, String) async -> Void)?
    private var appMessageHandler: (@Sendable (String, JSONValue, String) async -> Void)?

    public init(
        identity: DeviceIdentity, store: any PairedDeviceStore,
        dialer: any PeerDialer, config: Config,
        discovery: (any PeerDiscovery)? = nil,
        rendezvousDiscovery: HydrangeaRendezvousDiscovery? = nil,
        candidatePlanner: PeerConnectionCandidatePlanner = PeerConnectionCandidatePlanner(),
        storageAdvertisement: @escaping @Sendable () async -> WireHydrangeaStoragePresence? = {
            nil
        }
    ) {
        self.identity = identity
        self.store = store
        self.dialer = dialer
        self.discovery = discovery
        self.rendezvousDiscovery = rendezvousDiscovery
        self.candidatePlanner = candidatePlanner
        self.config = config
        self.storageAdvertisement = storageAdvertisement
    }

    // MARK: - Lifecycle

    /// Start dialing every stored peer Mac; the stream publishes the full presence list on
    /// every change (the app mirrors it into observable state).
    public func start() -> AsyncStream<[PeerPresence]> {
        running = true
        let stream = AsyncStream<[PeerPresence]> { continuation in
            self.emit = continuation
        }
        Task { await self.reconcile() }
        return stream
    }

    /// Where `stop()` reports itself (the `mesh-lifecycle` category). Tests capture it.
    private var lifecycleLog: @Sendable (String) -> Void = { message in
        meshLifecycleLog.notice("\(message, privacy: .public)")
    }

    func setLifecycleLog(_ log: @escaping @Sendable (String) -> Void) { lifecycleLog = log }

    public func stop() {
        // One persisted line per stop of a running client: closing every outbound connection is
        // half of a whole-generation teardown (a peer, 2026-10-28).
        if running {
            lifecycleLog(
                "peer client stopping peers=\(presence.count) loops=\(loops.count) "
                    + "connections=\(liveClients.count)")
        }
        running = false
        for task in loops.values { task.cancel() }
        loops.removeAll()
        promotedLANEndpoints.removeAll()
        skipLANOptimization.removeAll()
        for client in liveClients.values {
            Task { await client.disconnect() }
        }
        liveClients.removeAll()
        peerCapabilities.removeAll()
        for sink in transferSinks.values { sink.yield(.disconnected("mesh stopped")); sink.finish() }
        transferSinks.removeAll()
        for sink in fetchSinks.values { sink.continuation.yield(.disconnected); sink.continuation.finish() }
        fetchSinks.removeAll()
        for continuation in openSessionSubs.values {
            continuation.yield(.disconnected)
            continuation.finish()
        }
        openSessionSubs.removeAll()
        for id in presence.keys {
            presence[id]?.connected = false
            presence[id]?.transport = nil
        }
        publish()
        emit?.finish()
        emit = nil
    }

    /// Current presence list (pull companion to the `start()` stream).
    public func presences() -> [PeerPresence] { sortedPresence() }

    /// What a lock acquire against a device would meet right now (HYDRANGEA_SHARDING §17.5): the
    /// `nil` `hydrangeaLockAcquire` returns carries no cause, so the app asks here while it keeps
    /// waiting for an unreachable authority and tells the user why.
    public enum LockAuthorityConnection: Sendable, Equatable {
        /// A live session that can serve locks. A `nil` acquire in this state means the wire
        /// dropped mid-wait.
        case connected(label: String?)
        /// No live session; `dialFailure` is the last redial's reason when one has failed.
        case notConnected(label: String?, dialFailure: PeerDialFailure?)
        /// Connected, but the peer predates the lock verbs.
        case peerCannotServeLocks(label: String?)
        /// Not a peer this host knows.
        case unknownPeer
    }

    /// Read-only: the lock-acquire reachability of `deviceID`, from the same state the acquire
    /// itself consults.
    public func lockAuthorityConnection(to deviceID: String) -> LockAuthorityConnection {
        let known = presence[deviceID]
        let label = known?.label
        guard liveClients[deviceID] != nil else {
            guard known != nil else { return .unknownPeer }
            return .notConnected(label: label, dialFailure: known?.dialFailure)
        }
        guard peerCapabilities[deviceID]?.canServeHydrangea == true else {
            return .peerCannotServeLocks(label: label)
        }
        return .connected(label: label)
    }

    public struct PathHeartbeatConfig: Sendable {
        public var hub: PathHeartbeatHub
        public var interval: Duration
        /// Only peers this returns true for are probed (the node asks for owners it may fail over).
        public var shouldProbe: @Sendable (String) -> Bool
        public var now: @Sendable () -> Date
        public var sleep: @Sendable (Duration) async throws -> Void

        public init(
            hub: PathHeartbeatHub, interval: Duration = .milliseconds(100),
            shouldProbe: @escaping @Sendable (String) -> Bool = { _ in true },
            now: @escaping @Sendable () -> Date = Date.init,
            sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) {
            self.hub = hub
            self.interval = interval
            self.shouldProbe = shouldProbe
            self.now = now
            self.sleep = sleep
        }
    }

    /// Probe LAN connections with the wire's existing ping at `interval` and feed `hub` with the
    /// round trips and silences. Takes effect for connections that become ready afterwards. Relay
    /// and tailnet connections are never probed; they only mark the peer as not direct.
    public func setPathHeartbeat(_ config: PathHeartbeatConfig?) {
        pathHeartbeat = config
    }

    /// Route rosters gossiped by peer Macs into the app's single merge path (mesh "join").
    public func setMeshRosterHandler(_ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void) {
        mergeRoster = handler
    }

    /// Route grants hosts return in `Welcome.grant` (this device paired as a guest) to a store.
    /// Parameters: the grant, the host's device ID. Nil clears it.
    public func setReceivedGrantHandler(
        _ handler: (@Sendable (GuestGrant, String) async -> Void)?
    ) {
        receivedGrantHandler = handler
    }

    /// Hand `grant` to the received-grant handler when it is ours: it names this device, was
    /// issued by the host that sent it, and verifies against that host's pinned signing key.
    /// Anything else is dropped.
    private func deliverReceivedGrant(
        _ grant: GuestGrant?, from deviceID: String, signingKey: Data?
    ) async {
        guard let grant, let handler = receivedGrantHandler,
              grant.deviceID == config.deviceID, grant.grantedBy == deviceID,
              let signingKey, grant.verify(signingPublicKey: signingKey)
        else { return }
        await handler(grant, deviceID)
    }

    /// Route runner-pool credentials shared by peer Macs into the app's merge path
    /// (HYDRANGEA_RUNNER item 4).
    public func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) {
        mergePoolCredential = handler
    }

    /// Wire the credential-mesh device handlers (HYDRANGEA_RUNNER §6, item 5): the manifest a
    /// runner is told, the sealing responder for its `credentialNeeded`, and the landing of a
    /// `credentialUpdate` it mirrors back. All route into `AppStore`'s `CredentialProvider`.
    public func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: (@Sendable ([CredentialTombstone], String) async -> Void)? = nil
    ) {
        credentialManifest = manifest
        sealCredentials = seal
        landCredentialUpdate = landUpdate
        landCredentialRevocation = landRevocation
    }

    /// Wire the authenticated sealing responder beside `setCredentialHandlers`: it is told which
    /// pin-verified peer asked and what kind this device pinned for it, so it can restrict a
    /// credential kind to one class of recipient. Installed separately rather than folded into
    /// `setCredentialHandlers` so a host that wires only the identity-free handlers keeps working —
    /// and keeps sealing no recipient-restricted kind.
    public func setAuthenticatedCredentialSealHandler(
        _ handler: @escaping @Sendable (
            WireCredentialNeed, String, PeerKind
        ) async -> SealedCredentialEnvelope?
    ) {
        authenticatedSealCredentials = handler
    }

    /// Wire the authenticated landing responder beside `setCredentialHandlers`, for the same reason
    /// as the seal handler above: a pushed `credentialUpdate` carries no trustworthy producer, so a
    /// kind whose merge is keyed by its producer needs the pin-verified device ID and pinned kind
    /// from the transport. Installed separately so a host that wires only the identity-free handlers
    /// keeps working — and keeps landing no producer-restricted kind.
    public func setAuthenticatedCredentialUpdateHandler(
        _ handler: @escaping @Sendable (SealedCredentialEnvelope, String, PeerKind) async -> Void
    ) {
        authenticatedLandCredentialUpdate = handler
    }

    /// Forward a mesh-wide credential deletion to every connected peer that accepts the verb
    /// (key deletion from any device) — the peer-ward leg of tombstone propagation; each peer
    /// applies it (a replay no-ops there) and fans it out to *its* clients in turn.
    public func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        guard !tombstones.isEmpty else { return }
        let ordinary = tombstones.filter { !$0.kind.isVaultEntry }
        let carriesVault = ordinary.count != tombstones.count
        for (deviceID, client) in liveClients
        where peerCapabilities[deviceID]?.canRevokeCredentials == true {
            // Vault plan §6.1: no vault tombstone to a peer that did not advertise `canHoldVaultEntries`, nor to one
            // pinned here as a guest (tenancy T3 N1: a guest receives nothing from the vault). The pin is read fresh,
            // as `pushCredentialProvision` does, so a host made a guest since its session began is caught.
            var sent = peerCapabilities[deviceID]?.canHoldVaultEntries == true ? tombstones : ordinary
            if carriesVault, sent.count != ordinary.count {
                if let pin = await store.device(deviceID), pin.isGuest { sent = ordinary }
                // The session may have dropped or been replaced while the pin was read.
                guard let live = liveClients[deviceID], live === client else { continue }
                if peerCapabilities[deviceID]?.canHoldVaultEntries != true { sent = ordinary }
            }
            guard !sent.isEmpty else { continue }
            await client.send(.credentialRevoke(sent))
        }
    }

    /// Whether `deviceID`'s live session's `Welcome` advertised `canHoldVaultEntries` (credential vault plan §6.1). False
    /// when no session to it is live.
    package func peerAdvertisesVaultEntries(_ deviceID: String) async -> Bool {
        liveClients[deviceID] != nil && peerCapabilities[deviceID]?.canHoldVaultEntries == true
    }

    /// Whether `deviceID`'s live session's `Welcome` advertised `canHostVaultExecutors` (credential vault plan §6.2): a
    /// broker opens `org.hydrangea.vault.fill` only to a host for which this is true. False when no session to it is live.
    package func peerHostsVaultExecutors(_ deviceID: String) async -> Bool {
        liveClients[deviceID] != nil && peerCapabilities[deviceID]?.canHostVaultExecutors == true
    }

    /// Push vault records to one host this device dialed (`ClientMsg.credentialProvision`), the client-to-host leg of
    /// vault replication (vault plan §6.1.2). Carries vault records only: every record whose kind is not a vault kind is
    /// dropped first. False, sending nothing, when the host is not live, did not advertise `canHoldVaultEntries`, is
    /// pinned here as a guest, or no vault record remains.
    @discardableResult
    package func pushCredentialProvision(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        let records = envelope.records.filter { $0.kind.isVaultEntry }
        guard !records.isEmpty, let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canHoldVaultEntries == true
        else { return false }
        // Guests receive nothing from the vault in V2 (tenancy T3 N1); the pin is read fresh, as `consume` does.
        if let pin = await store.device(deviceID), pin.isGuest { return false }
        // The session may have dropped or been replaced while the pin was read.
        guard let live = liveClients[deviceID], live === client,
              peerCapabilities[deviceID]?.canHoldVaultEntries == true
        else { return false }
        await client.send(.credentialProvision(SealedCredentialEnvelope(records: records)))
        return true
    }

    /// `envelope` without vault records when the peer did not advertise `canHoldVaultEntries`; nil when nothing remains.
    static func vaultFiltered(
        _ envelope: SealedCredentialEnvelope, peerHoldsVaultEntries: Bool
    ) -> SealedCredentialEnvelope? {
        guard !peerHoldsVaultEntries, envelope.records.contains(where: { $0.kind.isVaultEntry }) else {
            return envelope
        }
        let records = envelope.records.filter { !$0.kind.isVaultEntry }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    /// Route a peer's delegated intelligence requests (HYDRANGEA_RUNNER §5) into this
    /// device's provider (`IntelligenceDelegateExecutor` over `AppStore.intelligence`).
    public func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) {
        intelligenceExecutor = handler
    }

    /// Route peers' `chatStarted` dispatch acks (mesh dispatch) to the app's correlation map.
    public func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) {
        chatStartedHandler = handler
    }

    /// Route peers' `projectCreated` outcomes (dispatch-time cloning) to the app's map.
    public func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) {
        projectCreatedHandler = handler
    }

    public func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) {
        appMessageHandler = handler
    }

    /// Route peers' mesh casts into the app's single ingest path, and supply the cursors each
    /// (re)connect subscribes with (mesh casting).
    public func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerCastEvent, String) async -> Void
    ) {
        castCursorProvider = cursors
        castHandler = ingest
    }

    /// Route a peer's transcript revert/undo into the app so it can truncate any mirror it holds
    /// for that session (full-transcript mesh sync). The open-remote-session view is shrunk
    /// separately via the `.reverted` stream update; this keeps the on-disk mirror in step.
    /// Parameters: sessionID, throughSeq, the owner's post-revert epoch (nil from an old host),
    /// and the sending peer's deviceID.
    public func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) {
        revertHandler = handler
    }

    /// Push a fresh roster to every connected peer Mac that speaks roster gossip (mesh "join").
    /// Called by the app when membership changed so still-connected peers converge immediately.
    public func pushRoster(_ push: MeshRosterPush) async {
        for (deviceID, client) in liveClients
        where peerCapabilities[deviceID]?.canSyncRoster == true {
            await client.send(.meshRoster(await roster(push, for: deviceID)))
        }
    }

    /// This Mac's current group view (live members + tombstones) built from the shared store, for
    /// gossiping to `deviceID` on connect, filtered for that peer.
    private func localMeshRoster(for deviceID: String) async -> MeshRosterPush {
        await roster(
            MeshRosterPush(
                members: await store.all().map(MeshMember.init(pinned:)),
                tombstones: await store.tombstones()),
            for: deviceID)
    }

    /// `push` as peer `deviceID` may receive it (tenancy plan §3.5, rules 4 and 7; §7.1): keyed on
    /// its pin and the `canEnforceGuests` bit its welcome advertised (G5). Unchanged when the push
    /// holds no guest and the peer is not one.
    private func roster(_ push: MeshRosterPush, for deviceID: String) async -> MeshRosterPush {
        MeshRosterFilter.outbound(
            push, to: deviceID, recipient: await store.device(deviceID),
            recipientEnforcesGuests: peerCapabilities[deviceID]?.canEnforceGuests == true)
    }

    /// This Mac's own dialable addresses — sent in every hello, and pushed to connected peers
    /// that accept `addressUpdate` when they change (e.g. the LAN listener moved ports).
    public func setLocalAddresses(_ addresses: PeerAddresses?) {
        localAddresses = addresses
        guard let addresses else { return }
        for (deviceID, client) in liveClients
        where peerCapabilities[deviceID]?.canUpdateAddresses == true {
            Task { await client.send(.addressUpdate(addresses)) }
        }
    }

    /// React to a network path change (Wi-Fi ⇄ cellular ⇄ wired) by dropping any live connection
    /// that can't survive it, so its `manage` loop redials at once over a still-valid path instead
    /// of blocking on a half-open socket. This is the missing proactive signal behind "a Mac stays
    /// stuck on LAN after leaving Wi-Fi": a dead LAN `NWConnection` typically only goes `.waiting`
    /// (never `.failed`), so its `FrameChannel` stream never ends and `consume` waits forever —
    /// TCP keepalive is the sole backstop, and up to a minute away.
    ///
    /// A LAN (or relay) connection is pinned to the interface it opened on, so leaving that network
    /// makes it a guaranteed stall — drop it. A tailnet connection rides tsnet's userspace WireGuard,
    /// which re-homes onto the new interface itself, so it's left intact (dropping a working tunnel
    /// would only cost a needless reconnect). Disconnecting ends the channel's stream, which returns
    /// `consume` and lets `manage` rebuild its candidate list — Relay first when available, then
    /// direct fallbacks if that baseline cannot be opened.
    public func networkPathChanged() async {
        resetRedialBackoff(force: false)
        for (deviceID, client) in liveClients {
            switch presence[deviceID]?.transport {
            // A direct (hole-punched) path is interface-pinned like LAN/relay; dropping it
            // reconnects via relay, and the upgrade re-runs on the new network.
            case .lan, .relay, .direct:
                await client.disconnect()
            case .tailnet, .none:
                break
            }
        }
    }

    /// Force a post-wake convergence pass. A Dark Wake may run user space only briefly and can
    /// break a transport without delivering every live update. Reconnecting LAN/relay sessions
    /// runs the normal hello bootstrap; surviving tailnet sessions explicitly pull authoritative
    /// snapshots and send fresh cast cursors so the peer replays every retained gap.
    public func refreshAfterWake(reconnectStaleTransports: Bool = true) async {
        resetRedialBackoff(force: true)
        if reconnectStaleTransports { await networkPathChanged() }
        let clients = liveClients
        for (deviceID, client) in clients {
            await client.send(.listSessions)
            await client.send(.listDashboard)
            if peerCapabilities[deviceID]?.canListPeers == true {
                await client.send(.listPeers)
            }
            if peerCapabilities[deviceID]?.canCast == true, let castCursorProvider {
                await client.send(.castSubscribe(CastSubscribe(
                    cursors: await castCursorProvider())))
            }
        }
    }

    // MARK: - Session transfer channel (mesh P5)

    /// Whether a peer is connected and advertised that it can receive a session transfer.
    public func canTransfer(to deviceID: String) -> Bool {
        (presence[deviceID]?.connected ?? false) && (presence[deviceID]?.canReceiveSessionTransfer ?? false)
    }

    /// Open a transfer channel over the live connection to `deviceID` (mesh P5). Returns nil if
    /// that peer isn't connected. The returned channel sends transfer verbs over the peer's
    /// `SyncClient` and surfaces its replies; `closeTransferChannel` when the transfer ends.
    public func openTransferChannel(to deviceID: String) -> PeerClientTransferChannel? {
        guard liveClients[deviceID] != nil else { return nil }
        transferSinks[deviceID]?.finish()  // supersede any stale sink
        let (stream, continuation) = AsyncStream<TransferReply>.makeStream()
        transferSinks[deviceID] = continuation
        return PeerClientTransferChannel(peerClient: self, deviceID: deviceID, stream: stream)
    }

    /// Send one transfer verb to a peer's live client (called by `PeerClientTransferChannel`).
    func sendTransfer(_ msg: ClientMsg, to deviceID: String) async {
        guard let client = liveClients[deviceID] else {
            transferSinks[deviceID]?.yield(.disconnected("the other Mac is offline"))
            return
        }
        await client.send(msg)
    }

    /// Tear down a peer's transfer channel when the transfer completes or aborts.
    public func closeTransferChannel(to deviceID: String) {
        transferSinks[deviceID]?.finish()
        transferSinks[deviceID] = nil
    }

    // MARK: - Open remote session (mesh session sync)

    /// Subscribe to a peer Mac's session and stream its transcript/approvals here so the app can
    /// render + interact with it. Supersedes any previously open remote session (one at a time).
    /// Returns an empty, immediately-finished stream if the peer isn't connected.
    /// `sinceSeq` resumes the subscription from a cursor: nil ⇒ the host's cold 200-event tail;
    /// a value (incl. 0) ⇒ the host replays every event after it (full-transcript mesh sync), so
    /// a viewer seeded from a local mirror fills only the gap — no cap, no hole.
    public func openRemoteSession(
        _ sessionID: SessionID, on deviceID: String, sinceSeq: UInt64? = nil
    ) -> AsyncStream<RemoteSessionUpdate> {
        let (stream, continuation) = AsyncStream<RemoteSessionUpdate>.makeStream()
        guard let client = liveClients[deviceID] else {
            continuation.finish()
            return stream
        }
        let key = SessionSubscriptionKey(deviceID: deviceID, sessionID: sessionID)
        openSessionSubs[key]?.finish()
        openSessionSubs[key] = continuation
        Task { await client.send(.subscribe(Subscribe(sessionID: sessionID, sinceSeq: sinceSeq, verbosity: .full))) }
        return stream
    }

    /// Open a live view (docs/REMOTE_LIVE_VIEWS.md) on a connected peer. Throws `unsupported`
    /// when the peer is offline or either side did not negotiate live views. Any number of views
    /// can be open at once, and none disturb the open remote-session subscription.
    public func openLiveView(
        namespace: String, sessionID: SessionID?, params: JSONValue = .null,
        resume: LiveViewResume? = nil, paused: Bool = false, on deviceID: String
    ) async throws -> LiveView {
        guard let client = liveClients[deviceID] else {
            throw WireError(code: .unsupported, message: "peer not connected")
        }
        return try await client.openView(
            namespace: namespace, sessionID: sessionID, params: params, resume: resume,
            paused: paused)
    }

    /// Fetch a session's full transcript after `afterSeq` from a peer (full-transcript mesh sync),
    /// streaming the holder's `transcriptChunk`/`complete`/`unavailable` replies here. `afterSeq
    /// == 0` pulls the whole transcript (with header); a positive cursor tops up an existing
    /// mirror. Returns an immediately-`disconnected` stream if the peer is offline or predates the
    /// `canSyncTranscripts` capability. Unlike `openRemoteSession`, several of these can run at
    /// once (keyed by request id), and none disturb the one open remote-session view.
    public func fetchTranscript(
        _ sessionID: SessionID, afterSeq: UInt64, from deviceID: String
    ) -> AsyncStream<TranscriptFetchUpdate> {
        let (stream, continuation) = AsyncStream<TranscriptFetchUpdate>.makeStream()
        guard let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canSyncTranscripts == true else {
            continuation.yield(.disconnected)
            continuation.finish()
            return stream
        }
        let requestID = UUID().uuidString
        fetchSinks[requestID] = (deviceID, continuation)
        Task {
            await client.send(.fetchTranscript(
                TranscriptFetch(requestID: requestID, sessionID: sessionID, afterSeq: afterSeq)))
        }
        return stream
    }

    /// Finish and forget a fetch sink once its stream reaches a terminal reply (or the caller
    /// stops draining) — called from the reply routing below.
    private func finishFetch(_ requestID: String) {
        fetchSinks[requestID]?.continuation.finish()
        fetchSinks[requestID] = nil
    }

    // MARK: - Session diff fetch (tenancy T4)

    /// What `PeerClient.fetchDiff` is waiting for: the callers that asked for one (device, session)
    /// while a single `ClientMsg.fetchDiff` is in flight.
    private struct DiffWaiters {
        /// The id of the caller that sent the request; the deadline watcher settles only the
        /// request it was started for.
        let token: Int
        var callers: [Int: CheckedContinuation<PeerDiffResult, Never>]
        var deadline: Task<Void, Never>?
    }
    /// In-flight diff requests by (device, session). `ClientMsg.fetchDiff` carries no request id, so
    /// the key is all a reply can be matched by (see `consume`'s `.sessionDiff` and `.wireError`
    /// arms); a second call for a key already here joins the request instead of sending another.
    private var diffWaiters: [SessionSubscriptionKey: DiffWaiters] = [:]
    private var diffCallerSeq = 0

    /// T4: the host's `WireSessionDiff` for one session, correlated by (device, session): a second
    /// call for the same key while one is in flight joins it. `.notConnected` when this device has
    /// no live connection to `deviceID` (or it drops while the diff is awaited), `.refused` with the
    /// host's `WireError` when the host answers that it has no diff for the session (a guest
    /// refused gets `.unknownSession`, existence not disclosed), `.timedOut` when nothing came back
    /// within `timeout`. A cancelled caller leaves with `.timedOut`. A request the connection did not take (its send
    /// answered anything but `.sent`) is `.notConnected` at once, without waiting out `timeout`.
    package func fetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration = .seconds(15)
    ) async -> PeerDiffResult {
        guard let client = liveClients[deviceID] else { return .notConnected }
        let key = SessionSubscriptionKey(deviceID: deviceID, sessionID: sessionID)
        diffCallerSeq += 1
        let callerID = diffCallerSeq
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if var joined = diffWaiters[key] {
                    joined.callers[callerID] = continuation
                    diffWaiters[key] = joined
                    return
                }
                let deadline = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    await self?.diffDeadlinePassed(key, token: callerID)
                }
                diffWaiters[key] = DiffWaiters(
                    token: callerID, callers: [callerID: continuation], deadline: deadline)
                // A request that was not sent will never be answered: its waiters leave at once, not after `timeout`.
                Task { [weak self] in
                    let sent = await client.send(.fetchDiff(sessionID))
                    if sent != .sent { await self?.diffNotSent(key, token: callerID) }
                }
            }
        } onCancel: {
            Task { await self.abandonDiff(key, callerID: callerID) }
        }
    }

    /// Settles every caller waiting on `key` with `result` and forgets the request. A reply or a
    /// deadline for a key nobody waits on is dropped.
    private func settleDiff(_ key: SessionSubscriptionKey, _ result: PeerDiffResult) {
        guard let waiters = diffWaiters.removeValue(forKey: key) else { return }
        waiters.deadline?.cancel()
        for continuation in waiters.callers.values { continuation.resume(returning: result) }
    }

    private func diffDeadlinePassed(_ key: SessionSubscriptionKey, token: Int) {
        guard diffWaiters[key]?.token == token else { return }
        settleDiff(key, .timedOut)
    }

    /// The request for `key` was not sent (the connection has no session, or the frame was refused): every caller waiting
    /// on it, those that joined included, leaves with `.notConnected`. Only the request `token` sent: a settled one, or a
    /// newer request for the same key, is left alone.
    private func diffNotSent(_ key: SessionSubscriptionKey, token: Int) {
        guard diffWaiters[key]?.token == token else { return }
        settleDiff(key, .notConnected)
    }

    /// One caller was cancelled: it leaves, the request stays for the others, and the last one out
    /// ends it (a late reply is then dropped).
    private func abandonDiff(_ key: SessionSubscriptionKey, callerID: Int) {
        guard var waiters = diffWaiters[key],
              let continuation = waiters.callers.removeValue(forKey: callerID) else { return }
        continuation.resume(returning: .timedOut)
        if waiters.callers.isEmpty {
            waiters.deadline?.cancel()
            diffWaiters[key] = nil
        } else {
            diffWaiters[key] = waiters
        }
    }

    /// Every diff waiting on `deviceID` settles with `result` (the connection is gone).
    private func settleDiffs(on deviceID: String, _ result: PeerDiffResult) {
        for key in Array(diffWaiters.keys) where key.deviceID == deviceID {
            settleDiff(key, result)
        }
    }

    // MARK: - Hydrangea replication fetches (HYDRANGEA_SHARDING §8.1)

    /// Route a peer's `hydrangeaHeadAdvanced` pushes into the app's sync coordinator.
    public func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) {
        hydrangeaHeadObserver = observer
    }

    /// A peer's full Hydrangea head state (`nil` project = all). nil when the peer is offline or
    /// predates `canServeHydrangea` — the coordinator treats it like any unreachable holder.
    public func fetchHydrangeaHeads(projectUUID: UUID?, from deviceID: String) async -> [HydrangeaHead]? {
        await fetchHydrangeaHeadsReply(projectUUID: projectUUID, from: deviceID)?.heads
    }

    /// The full reply, including the receiver's durable applied-pin proofs. Existing replication
    /// callers intentionally keep using `fetchHydrangeaHeads`; placement can opt into this richer
    /// view without changing the wire request or response.
    ///
    /// Single-flight per (peer, scope): a caller arriving while a fetch of the same peer and
    /// project scope is in flight joins it (one requestID on the wire, one assembly) and gets the
    /// same reply. Overlapping reconciles and the trace pass otherwise each sent a request, and
    /// the host's newer request for a scope supersedes the older one's stream, so none finished.
    public func fetchHydrangeaHeadsReply(
        projectUUID: UUID?, from deviceID: String
    ) async -> HydrangeaHeadsReply? {
        let reply = await awaitHydrangeaHeadsFetch(
            projectUUID: projectUUID, from: deviceID, sendsDigests: true, joiningOtherThan: nil)
        return reply.map { completingRetention($0, from: deviceID) }
    }

    /// Joins the in-flight fetch of `deviceID` and `projectUUID` (other than `excluded`), or sends
    /// one. A sent fetch carries the digest of every project held in `hydrangeaHeadsReceived` for
    /// its scope when `sendsDigests`; the reply it settles with is whole either way (unchanged
    /// projects filled back in, `completeHydrangeaHeadFetch`), before retention completion.
    private func awaitHydrangeaHeadsFetch(
        projectUUID: UUID?, from deviceID: String, sendsDigests: Bool,
        joiningOtherThan excluded: String?
    ) async -> HydrangeaHeadsReply? {
        guard let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canServeHydrangea == true else { return nil }
        hydrangeaHeadWaiterSeq += 1
        let waiterID = hydrangeaHeadWaiterSeq
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let joined = hydrangeaHeadSinks.first(where: { requestID, sink in
                    requestID != excluded && sink.deviceID == deviceID
                        && hydrangeaHeadPushesDuringFetch[requestID]?.projectUUID == projectUUID
                })?.key {
                    hydrangeaHeadSinks[joined]?.waiters[waiterID] = continuation
                    hydrangeaHeadWaiterFetch[waiterID] = joined
                    return
                }
                let requestID = UUID().uuidString
                hydrangeaHeadSinks[requestID] = (deviceID, [waiterID: continuation])
                hydrangeaHeadWaiterFetch[waiterID] = requestID
                hydrangeaHeadAssemblies[requestID] = HydrangeaHeadsAssembly()
                hydrangeaHeadProgressAt[requestID] = hydrangeaHeadsClock.now()
                hydrangeaHeadPushesDuringFetch[requestID] = (projectUUID, [])
                let digests = sendsDigests
                    ? receivedHeadsDigests(projectUUID: projectUUID, from: deviceID) : [:]
                hydrangeaHeadDigestsSent[requestID] = digests
                let projectDigests = digests.isEmpty
                    ? nil
                    : digests.map { HydrangeaProjectHeadsDigest(projectUUID: $0.key, digest: $0.value) }
                        .sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString }
                Task {
                    await client.send(.fetchHydrangeaHeads(
                        HydrangeaHeadsFetch(
                            requestID: requestID, projectUUID: projectUUID,
                            projectDigests: projectDigests)))
                }
                hydrangeaHeadWatchers[requestID] = watchHydrangeaHeadFetch(requestID)
            }
        } onCancel: {
            Task { await self.cancelHydrangeaHeadWaiter(waiterID) }
        }
    }

    /// The heads each peer last reported, per project, exactly as its host sent them (projected
    /// and retention-bounded, before `completingRetention`): the last whole heads reply, with the
    /// peer's pushes folded in since. The digests a fetch sends are computed from this, and a
    /// project the host marks unchanged is filled back in from it. Kept across reconnects, which
    /// is when it saves the most: a reconnect with nothing changed moves digests, not heads.
    /// In the order the peer sent them, so a reply whose projects were all unchanged hands its
    /// caller the snapshot in the same order as the full reply did.
    var hydrangeaHeadsReceived: [String: [HydrangeaHead]] = [:] {
        // Assigned in the observer itself, which does not re-enter it.
        didSet {
            if let pruned = prunedHydrangeaHeadsReceived(changedFrom: oldValue) {
                hydrangeaHeadsReceived = pruned
            }
        }
    }
    /// The digests each heads fetch in flight sent, by requestID.
    private var hydrangeaHeadDigestsSent: [String: [UUID: String]] = [:]

    private func receivedHeadsDigests(projectUUID: UUID?, from deviceID: String) -> [UUID: String] {
        HydrangeaHeadsDigest.digests(byProject: (hydrangeaHeadsReceived[deviceID] ?? []).filter {
            projectUUID == nil || $0.key.projectUUID == projectUUID
        })
    }

    /// A whole heads reply (every page in): unchanged projects are filled back in under the
    /// re-verify rule (`HydrangeaHeadsDigest.resolvingUnchanged`), and any that fail it are fetched
    /// again without a digest before anything is settled. The fetch stays in flight meanwhile, so
    /// its deadline and cancellation still apply, and a re-fetch that fails settles it nil.
    private func completeHydrangeaHeadFetch(_ requestID: String, _ whole: HydrangeaHeadsReply) {
        guard let sink = hydrangeaHeadSinks[requestID] else { return }
        let received = hydrangeaHeadsReceived[sink.deviceID] ?? []
        var resolution = HydrangeaHeadsDigest.resolvingUnchanged(
            whole.heads, unchanged: whole.unchangedProjects,
            sent: hydrangeaHeadDigestsSent[requestID] ?? [:],
            held: Dictionary(grouping: received, by: \.key.projectUUID))
        // The kept projects' heads, verified just now, in the order they were received.
        let kept = Set(whole.unchangedProjects).subtracting(resolution.refetch)
        if !kept.isEmpty {
            resolution.heads = received.filter { kept.contains($0.key.projectUUID) }
                + resolution.heads.filter { !kept.contains($0.key.projectUUID) }
        }
        guard !resolution.refetch.isEmpty else {
            finishHydrangeaHeadFetch(requestID, heads: resolution.heads, whole: whole)
            return
        }
        hydrangeaHeadProgressAt[requestID] = hydrangeaHeadsClock.now()
        hydrangeaHeadsRefetchedProjects += resolution.refetch.count
        Task {
            var heads = resolution.heads
            for project in resolution.refetch {
                guard let again = await self.awaitHydrangeaHeadsFetch(
                    projectUUID: project, from: sink.deviceID, sendsDigests: false,
                    joiningOtherThan: requestID)
                else {
                    self.cancelHydrangeaHeadFetch(requestID)
                    return
                }
                heads += again.heads.filter { $0.key.projectUUID == project }
            }
            self.finishHydrangeaHeadFetch(requestID, heads: heads, whole: whole)
        }
    }

    /// How many unchanged projects failed the re-verify and were fetched again. Read by tests.
    private(set) var hydrangeaHeadsRefetchedProjects = 0

    private func finishHydrangeaHeadFetch(
        _ requestID: String, heads: [HydrangeaHead], whole: HydrangeaHeadsReply
    ) {
        guard let sink = hydrangeaHeadSinks[requestID] else { return }
        let pending = hydrangeaHeadPushesDuringFetch[requestID]
        let reply = HydrangeaHeadsAssembly.folding(
            pending?.heads ?? [],
            into: HydrangeaHeadsReply(
                requestID: whole.requestID, heads: heads,
                appliedProjectPins: whole.appliedProjectPins))
        if let scope = pending?.projectUUID {
            // The project's heads fill its old slots in order (any extra go last), so the order
            // stays the peer's.
            var incoming = reply.heads.filter { $0.key.projectUUID == scope }.makeIterator()
            var received: [HydrangeaHead] = []
            for head in hydrangeaHeadsReceived[sink.deviceID] ?? [] {
                if head.key.projectUUID != scope {
                    received.append(head)
                } else if let next = incoming.next() {
                    received.append(next)
                }
            }
            while let next = incoming.next() { received.append(next) }
            hydrangeaHeadsReceived[sink.deviceID] = received
        } else {
            hydrangeaHeadsReceived[sink.deviceID] = reply.heads
        }
        settleHydrangeaHeadFetch(requestID, returning: reply)
    }

    /// One caller stopped waiting: it gets nil, and the fetch is abandoned only when no other
    /// caller is still waiting on it.
    private func cancelHydrangeaHeadWaiter(_ waiterID: Int) {
        guard let requestID = hydrangeaHeadWaiterFetch.removeValue(forKey: waiterID),
              let continuation = hydrangeaHeadSinks[requestID]?.waiters.removeValue(forKey: waiterID)
        else { return }
        continuation.resume(returning: nil)
        if hydrangeaHeadSinks[requestID]?.waiters.isEmpty == true {
            cancelHydrangeaHeadFetch(requestID)
        }
    }

    /// Starts the watcher that settles a heads fetch as nil once `hydrangeaHeadsPageDeadline` has
    /// passed since its request or its latest page, whichever is later (an inactivity deadline: a
    /// slow but steady paged reply is never cut off). It ends as soon as the fetch settles any
    /// other way (settling cancels it), and holds the client only while it looks, never while it
    /// sleeps.
    private func watchHydrangeaHeadFetch(_ requestID: String) -> Task<Void, Never> {
        let clock = hydrangeaHeadsClock
        return Task { [weak self] in
            var woke = false
            while !Task.isCancelled {
                guard let wait = await self?.hydrangeaHeadWatchWait(requestID, woke: woke)
                else { return }
                await clock.sleep(wait)
                woke = true
            }
        }
    }

    /// How long the watcher sleeps before looking again; nil once the fetch has settled (or this
    /// look found it past its deadline and settled it).
    private func hydrangeaHeadWatchWait(_ requestID: String, woke: Bool) -> Duration? {
        if woke { hydrangeaHeadsWatchTicks += 1 }
        guard hydrangeaHeadSinks[requestID] != nil, let since = hydrangeaHeadProgressAt[requestID]
        else { return nil }
        let idle = since.duration(to: hydrangeaHeadsClock.now())
        if idle >= Self.hydrangeaHeadsPageDeadline {
            cancelHydrangeaHeadFetch(requestID)
            return nil
        }
        return min(Self.hydrangeaHeadsPageDeadline - idle, hydrangeaHeadsClock.tick)
    }

    /// The clock the heads page deadline reads, and the longest its watcher sleeps between looks
    /// (the deadline itself in production, so a watcher wakes about once a minute). Tests inject a
    /// manual clock and a short tick.
    struct HydrangeaHeadsClock: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var tick: Duration = PeerClient.hydrangeaHeadsPageDeadline
        var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    private var hydrangeaHeadsClock = HydrangeaHeadsClock()
    /// When each in-flight heads fetch was sent or last received a page.
    private var hydrangeaHeadProgressAt: [String: ContinuousClock.Instant] = [:]
    /// How many times a heads watcher woke to look. Read by tests as a barrier.
    private(set) var hydrangeaHeadsWatchTicks = 0
    /// Peers already logged for a heads reply past the assembly bounds (logged once per peer).
    private var hydrangeaHeadsOverBoundLogged: Set<String> = []
    /// The last full retained-root list completed per lane (bounded lanes only), so the next
    /// bounded head of the lane completes locally from it plus its own tail
    /// (`HydrangeaRetentionRoots.completed`) instead of paging the whole list again.
    /// Least recently used lanes leave past `retainedRootsCacheLanes` lanes or
    /// `retainedRootsCacheMaxRoots` roots (`rememberRetainedRoots`).
    private(set) var retainedRootsCache: [HydrangeaStoredHeadKey: [HydrangeaRetainedRestoreRoot]] =
        [:]
    /// `retainedRootsCache`'s lanes, least recently used first.
    private var retainedRootsCacheOrder: [HydrangeaStoredHeadKey] = []
    static let retainedRootsCacheLanes = 8
    /// About 64 MiB of roots at ~230 bytes each.
    static let retainedRootsCacheMaxRoots = 64 * 1024 * 1024 / 230
    /// The newest position seen per bounded lane, from pushes, replies and completed heads, so a
    /// page-in of an older head that finishes late never reaches the observer after a newer one.
    private var retainedRootsNewest: [HydrangeaStoredHeadKey: (UInt64, UInt64)] = [:]
    /// When each peer's `hydrangeaHeadsReceived` last changed.
    private var hydrangeaHeadsReceivedAt: [String: ContinuousClock.Instant] = [:]
    /// When each peer last went from connected to disconnected.
    private var hydrangeaDisconnectedAt: [String: ContinuousClock.Instant] = [:]
    /// A disconnected peer's received heads are dropped this long after they last changed or the
    /// peer disconnected, whichever is later; an unpaired peer's at once. Long enough that a
    /// reconnect after a night asleep still sends digests rather than refetching every head.
    static let hydrangeaHeadsReceivedRetention: Duration = .seconds(6 * 3600)
    /// Roots page-ins in flight, one per lane and head, whoever asked.
    private var retainedRootsPageIns: [String: Task<HydrangeaHead?, Never>] = [:]
    /// How long a roots view may go without a frame before it is abandoned.
    var retainedRootsIdleDeadline: Duration = .seconds(60)

    func setHydrangeaHeadsClock(_ clock: HydrangeaHeadsClock) { hydrangeaHeadsClock = clock }

    /// Heads the peer pushed (`hydrangeaHeadAdvanced`) while each heads fetch was in flight, with
    /// the fetch's project scope. The host builds its snapshot once, then sends it page by page,
    /// so a head pushed meanwhile can be newer than the snapshot's; the completed reply folds it
    /// in (`HydrangeaHeadsAssembly.folding`) so applying the reply never regresses it. Heads the
    /// peer reported before the fetch are not consulted: its full report may lower them.
    private var hydrangeaHeadPushesDuringFetch:
        [String: (projectUUID: UUID?, heads: [HydrangeaHead])] = [:]

    private func noteHeadPushedDuringFetches(_ head: HydrangeaHead, from deviceID: String) {
        // The received copy follows the peer's pushes too (monotonically, as a reply folds them),
        // so the next fetch's digest is of what the peer last said. A push that lands while a
        // fetch is out changes that copy, and the unchanged re-verify then refetches the project.
        // (`folding` adds a head only to a project the copy already holds heads of.)
        if let held = hydrangeaHeadsReceived[deviceID], !held.isEmpty {
            hydrangeaHeadsReceived[deviceID] = HydrangeaHeadsAssembly.folding(
                [head], into: HydrangeaHeadsReply(requestID: "", heads: held)).heads
        }
        for (requestID, sink) in hydrangeaHeadSinks where sink.deviceID == deviceID {
            guard var pending = hydrangeaHeadPushesDuringFetch[requestID],
                pending.projectUUID == nil || pending.projectUUID == head.key.projectUUID
            else { continue }
            pending.heads.append(head)
            hydrangeaHeadPushesDuringFetch[requestID] = pending
        }
    }

    /// The requestIDs of the heads fetches in flight. Read by tests.
    var hydrangeaHeadFetchRequestIDs: [String] { hydrangeaHeadSinks.keys.sorted() }
    /// How many callers wait on each heads fetch in flight. Read by tests.
    var hydrangeaHeadFetchWaiterCounts: [String: Int] {
        hydrangeaHeadSinks.mapValues { $0.waiters.count }
    }
    /// The deadline watchers of the heads fetches in flight. Read by tests.
    var hydrangeaHeadWatcherTasks: [String: Task<Void, Never>] { hydrangeaHeadWatchers }

    /// One `hydrangeaHeads` frame: completes its fetch when it is the last (or only) page,
    /// otherwise is held until the rest arrive. A page out of order fails the fetch (nil) rather
    /// than hand the caller a snapshot with a hole in it, and so does a reply past the assembly
    /// bounds (`HydrangeaHeadsAssembly.maxPages` / `maxBytes`).
    func receiveHydrangeaHeadsPage(_ reply: HydrangeaHeadsReply) {
        guard let sink = hydrangeaHeadSinks[reply.requestID] else { return }
        var assembly = hydrangeaHeadAssemblies[reply.requestID] ?? HydrangeaHeadsAssembly()
        switch assembly.add(reply, wireDialect: peerWireDialects[sink.deviceID] ?? .v1) {
        case .incomplete:
            hydrangeaHeadAssemblies[reply.requestID] = assembly
            hydrangeaHeadProgressAt[reply.requestID] = hydrangeaHeadsClock.now()
        case .complete(let whole):
            completeHydrangeaHeadFetch(reply.requestID, whole)
        case .invalid:
            cancelHydrangeaHeadFetch(reply.requestID)
        case .overBound:
            if hydrangeaHeadsOverBoundLogged.insert(sink.deviceID).inserted {
                lifecycleLog(
                    "peer \(PeerDialFailure.shortID(sink.deviceID)) heads reply is past the "
                        + "assembly bounds (\(HydrangeaHeadsAssembly.maxPages) pages, "
                        + "\(HydrangeaHeadsAssembly.maxBytes) bytes): treating the peer as an "
                        + "unreachable holder")
            }
            cancelHydrangeaHeadFetch(reply.requestID)
        }
    }

    /// A host's whole-request refusal (`hydrangeaManifestUnavailable` with no id) answering a
    /// heads fetch: the host could not send the snapshot (a format it cannot serve, or one over
    /// the frame cap). Settles the fetch nil, which the coordinator treats as an unreachable
    /// holder. Returns false when `requestID` is not a heads fetch (it is a blob fetch's).
    private func refuseHydrangeaHeadFetch(_ requestID: String) -> Bool {
        guard hydrangeaHeadSinks[requestID] != nil else { return false }
        cancelHydrangeaHeadFetch(requestID)
        return true
    }

    /// Fetch manifest ciphertexts by id. Returns what the peer served (verified downstream by
    /// the store's put); missing/refused ids are simply absent, so the coordinator can fall
    /// through per id. Batches beyond the wire cap are requested sequentially.
    public func fetchHydrangeaManifests(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await fetchHydrangeaBlobs(
            ids: ids, projectUUID: projectUUID, from: deviceID,
            batchLimit: HydrangeaBlobsFetch.maxManifestIDs, asShards: false)
    }

    /// Fetch shard ciphertexts by id, acking each received frame (the §8.3 window's client
    /// half — the server sends more only as acks arrive).
    public func fetchHydrangeaShards(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await fetchHydrangeaBlobs(
            ids: ids, projectUUID: projectUUID, from: deviceID,
            batchLimit: HydrangeaBlobsFetch.maxShardIDs, asShards: true)
    }

    /// Deliberately `nonisolated`: every touch of actor state happens inside
    /// `fetchHydrangeaBlobBatch`, which enters the actor through its own prologue hop and
    /// returns as soon as its continuation resumes. When this loop was actor-isolated, the
    /// 6.4-snapshot optimizer dropped the hop back onto the actor after the continuation, so a
    /// second batch (a fresh project's >256 missing shards) re-entered the actor's state off
    /// the actor and aborted in the dynamic isolation check (canary 0.9.0 build 1009).
    private nonisolated func fetchHydrangeaBlobs(
        ids: [String], projectUUID: UUID, from deviceID: String, batchLimit: Int, asShards: Bool
    ) async -> [String: Data] {
        var out: [String: Data] = [:]
        var start = 0
        while start < ids.count {
            guard !Task.isCancelled else { break }
            let batch = Array(ids[start..<min(start + batchLimit, ids.count)])
            start += batch.count
            guard let served = await fetchHydrangeaBlobBatch(
                batch, projectUUID: projectUUID, from: deviceID, asShards: asShards)
            else { break }
            out.merge(served) { _, new in new }
        }
        return out
    }

    /// One wire batch; nil when the peer is offline or cannot serve Hydrangea. Nothing here may
    /// read or write actor state after the continuation resumes — see `fetchHydrangeaBlobs`.
    private func fetchHydrangeaBlobBatch(
        _ batch: [String], projectUUID: UUID, from deviceID: String, asShards: Bool
    ) async -> [String: Data]? {
        guard let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canServeHydrangea == true else { return nil }
        let requestID = UUID().uuidString
        // Keep the explicit non-Optional binding: returning the handler's result straight into
        // this Optional return type crashes 6.4-snapshot IRGen at -O ("Cannot dereference a
        // null Type!" while emitting the operation closure).
        let served: [String: Data] = await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<[String: Data], Never>) in
                hydrangeaBlobSinks[requestID] = HydrangeaBlobCollector(
                    deviceID: deviceID, acksShards: asShards, remaining: Set(batch),
                    continuation: continuation)
                Task {
                    await client.send(asShards
                        ? .fetchHydrangeaShards(HydrangeaBlobsFetch(
                            requestID: requestID, projectUUID: projectUUID, ids: batch))
                        : .fetchHydrangeaManifests(HydrangeaBlobsFetch(
                            requestID: requestID, projectUUID: projectUUID, ids: batch)))
                }
            }
        } onCancel: {
            Task { await self.cancelHydrangeaBlobFetch(requestID) }
        }
        return served
    }

    private func cancelHydrangeaHeadFetch(_ requestID: String) {
        settleHydrangeaHeadFetch(requestID, returning: nil)
    }

    /// Ends a heads fetch: forgets its state, cancels its watcher, and hands every caller waiting
    /// on it `reply`.
    private func settleHydrangeaHeadFetch(
        _ requestID: String, returning reply: HydrangeaHeadsReply?
    ) {
        hydrangeaHeadAssemblies[requestID] = nil
        hydrangeaHeadProgressAt[requestID] = nil
        hydrangeaHeadPushesDuringFetch[requestID] = nil
        hydrangeaHeadDigestsSent[requestID] = nil
        hydrangeaHeadWatchers.removeValue(forKey: requestID)?.cancel()
        guard let sink = hydrangeaHeadSinks.removeValue(forKey: requestID) else { return }
        for (waiterID, continuation) in sink.waiters {
            hydrangeaHeadWaiterFetch[waiterID] = nil
            continuation.resume(returning: reply)
        }
    }

    private func cancelHydrangeaBlobFetch(_ requestID: String) {
        guard let collector = hydrangeaBlobSinks.removeValue(forKey: requestID) else { return }
        collector.continuation.resume(returning: collector.blobs)
    }

    /// Acquire `paths` in a lock domain on the authority host `deviceID` (HYDRANGEA_SHARDING
    /// §17.5) — the client half of the remote-arbitration proxy. Suspends until the final
    /// decision; `onQueued` fires if the authority parks the waiter first (drives the local
    /// "waiting" surface). Returns nil when the peer is unreachable, predates the verb, or
    /// disconnects mid-wait — the caller retries; it never treats nil as a grant (§17.3:
    /// unreachable ≠ dead, never fail open).
    public func hydrangeaLockAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        from deviceID: String, onQueued: @escaping @Sendable () -> Void = {}
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        guard let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canServeHydrangea == true else { return nil }
        let requestID = UUID().uuidString
        return await withCheckedContinuation { continuation in
            hydrangeaLockSinks[requestID] = HydrangeaLockSink(
                deviceID: deviceID, onQueued: onQueued, continuation: continuation)
            enqueueLockSend(client, .hydrangeaLockAcquire(HydrangeaLockRequest(
                requestID: requestID, projectUUID: projectUUID, domainRef: domainRef,
                sessionID: sessionID, paths: paths)))
        }
    }

    /// Queues a lock frame behind every lock frame queued before it (see `lockSendQueue`).
    private func enqueueLockSend(_ client: SyncClient, _ message: ClientMsg) {
        lockSendQueue.append((client, message))
        guard !lockSendDraining else { return }
        lockSendDraining = true
        Task { await self.drainLockSends() }
    }

    private func drainLockSends() async {
        // No suspension between the emptiness check and the flag, so a frame queued meanwhile is
        // either seen by this loop or starts the next drain.
        while !lockSendQueue.isEmpty {
            let next = lockSendQueue.removeFirst()
            await next.client.send(next.message)
        }
        lockSendDraining = false
    }

    /// Release a remote-arbitrated session's locks on the authority (`paths == nil` = all),
    /// carrying the §17.4 fence heads this landing host produced (already replicated by its
    /// own Hydrangea producer before this call). Returns true only after the authority confirms
    /// the release was applied and its ledger append quiesced. Old peers that do not acknowledge
    /// time out false, preserving the claim for retry rather than mistaking transport for commit.
    ///
    /// A release that carries a *writer-bearing* project-content head additionally requires the
    /// authority's `canMaterializeProjects`. That bit is the host's receive-direction promise that
    /// it understands writer-discriminated lanes; an authority without it would apply the fence
    /// heads into a single-lane view and silently collapse two writers' heads into one. Failing
    /// locally without sending keeps the claim for retry, which is the same fail-closed reading as
    /// an unreachable peer. Legacy single-lane releases are unaffected and still need only
    /// `canServeHydrangea`.
    @discardableResult
    public func hydrangeaLockRelease(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String]?,
        requiredHeads: [HydrangeaHead], from deviceID: String
    ) async -> Bool {
        guard let client = liveClients[deviceID],
              let capabilities = peerCapabilities[deviceID],
              capabilities.canServeHydrangea else { return false }
        if requiredHeads.contains(where: Self.isWriterBearingProjectContentHead),
           !capabilities.canMaterializeProjects { return false }
        let requestID = UUID().uuidString
        let outcome = await withCheckedContinuation { continuation in
            hydrangeaLockSinks[requestID] = HydrangeaLockSink(
                deviceID: deviceID, onQueued: {}, continuation: continuation)
            enqueueLockSend(client, .hydrangeaLockRelease(HydrangeaLockRequest(
                requestID: requestID, projectUUID: projectUUID, domainRef: domainRef,
                sessionID: sessionID, paths: paths,
                requiredHeads: requiredHeads.isEmpty ? nil : requiredHeads)))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                await self?.expireHydrangeaLockRequest(requestID)
            }
        }
        return outcome == .released
    }

    /// Try to take `paths` on the authority host `deviceID` for ONE holder (`sessionID`), without
    /// waiting (OPT-1.5): every path is decided on its own and the one decision names exactly which
    /// were granted and which were denied. Returns nil when the peer is not connected, when its
    /// current Welcome did not set `canTryAcquireLocks` (nothing is sent: an older host throws on
    /// the unknown tag), when the connection ends first, or when no decision arrives within the
    /// timeout (10 s). Nil is never a grant, and says nothing about what the host did: a request
    /// whose answer was lost may have granted its paths, and asking again under the same holder is
    /// idempotent (a path the holder already holds is granted). Paths: at most
    /// `HydrangeaLockTryLimits.maxPaths`; the caller chunks. `authorityEpoch` is carried for the
    /// fence step and is not enforced by this host yet.
    public func hydrangeaLockTryAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        authorityEpoch: UInt64?, from deviceID: String
    ) async -> HydrangeaLockTryDecision? {
        guard let client = liveClients[deviceID],
              peerCapabilities[deviceID]?.canTryAcquireLocks == true else { return nil }
        let requestID = UUID().uuidString
        let limit = hydrangeaLockTryTimeout
        return await withCheckedContinuation { continuation in
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                await self?.expireHydrangeaLockTry(requestID)
            }
            hydrangeaLockTrySinks[requestID] = HydrangeaLockTrySink(
                deviceID: deviceID, projectUUID: projectUUID, domainRef: domainRef,
                sessionID: sessionID, timeout: timeout, continuation: continuation)
            enqueueLockSend(client, .hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
                requestID: requestID, projectUUID: projectUUID, domainRef: domainRef,
                sessionID: sessionID, paths: paths, authorityEpoch: authorityEpoch)))
        }
    }

    /// Whether `deviceID`'s CURRENT connection's Welcome set `canTryAcquireLocks`: true or false
    /// for a live connection, nil when there is none (no live connection, so no current Welcome:
    /// nothing may be concluded about the host, and a kept Welcome of an earlier connection is not
    /// consulted). Read afresh on every request: a host that was replaced by an older build, or the
    /// other way round, is never judged by a connection that has ended.
    package func canTryAcquireLocks(on deviceID: String) -> Bool? {
        guard liveClients[deviceID] != nil, let capabilities = peerCapabilities[deviceID] else {
            return nil
        }
        return capabilities.canTryAcquireLocks
    }

    /// Test seam: how long a batched lock request waits for its decision (default 10 s).
    package func setHydrangeaLockTryTimeout(_ timeout: Duration) {
        hydrangeaLockTryTimeout = timeout
    }

    private func expireHydrangeaLockTry(_ requestID: String) {
        guard let sink = hydrangeaLockTrySinks.removeValue(forKey: requestID) else { return }
        sink.continuation.resume(returning: nil)
    }

    /// A batched decision arrived: it settles its request only when it comes from the peer the
    /// request went to and echoes the holder, project and domain the request named.
    private func settleHydrangeaLockTryDecision(
        _ decision: HydrangeaLockTryDecision, from deviceID: String
    ) {
        guard let sink = hydrangeaLockTrySinks[decision.requestID],
              sink.deviceID == deviceID, sink.projectUUID == decision.projectUUID,
              sink.domainRef == decision.domainRef, sink.sessionID == decision.sessionID
        else { return }
        hydrangeaLockTrySinks[decision.requestID] = nil
        sink.timeout.cancel()
        sink.continuation.resume(returning: decision)
    }

    /// A project-content head that names its producer lane: the two project-scoped streams
    /// (`history` and `worktreeSnapshot`) with no `sessionID`, carrying an `ownerDeviceID`.
    /// Session-scoped heads and legacy heads without a writer are single-lane by construction and
    /// stay outside the gate.
    static func isWriterBearingProjectContentHead(_ head: HydrangeaHead) -> Bool {
        guard head.ownerDeviceID != nil, head.key.sessionID == nil else { return false }
        switch head.key.stream {
        case .history, .worktreeSnapshot: return true
        case .nativeTranscript, .lock, .trace: return false
        }
    }

    private func expireHydrangeaLockRequest(_ requestID: String) {
        guard let sink = hydrangeaLockSinks.removeValue(forKey: requestID) else { return }
        sink.continuation.resume(returning: nil)
    }

    /// A lock decision arrived (§17.5): interim `queued` keeps the sink parked; any other
    /// correlated outcome settles it.
    private func settleHydrangeaLockDecision(_ decision: HydrangeaLockDecisionMsg) {
        guard let sink = hydrangeaLockSinks[decision.requestID] else { return }
        if decision.outcome == .queued {
            sink.onQueued()
            return
        }
        hydrangeaLockSinks[decision.requestID] = nil
        sink.continuation.resume(returning: decision.outcome)
    }

    /// One blob answered (data or unavailable) — settle the collector when its last id lands.
    private func settleHydrangeaBlob(
        requestID: String, id: String?, blob: Data?, on client: SyncClient?
    ) {
        guard var collector = hydrangeaBlobSinks[requestID] else { return }
        if let id {
            collector.remaining.remove(id)
            if let blob {
                collector.blobs[id] = blob
                if collector.acksShards, let client {
                    Task { await client.send(.hydrangeaShardAck(
                        HydrangeaShardAck(requestID: requestID, ids: [id]))) }
                }
            }
        } else {
            // Whole request refused (unsupported format) — settle with whatever landed.
            collector.remaining = []
        }
        if collector.remaining.isEmpty {
            hydrangeaBlobSinks[requestID] = nil
            collector.continuation.resume(returning: collector.blobs)
        } else {
            hydrangeaBlobSinks[requestID] = collector
        }
    }

    /// Stop viewing the open remote session: unsubscribe on the peer + end the stream.
    public func closeRemoteSession() {
        for (key, continuation) in openSessionSubs {
            if let client = liveClients[key.deviceID] {
                Task { await client.send(.unsubscribe(key.sessionID)) }
            }
            continuation.finish()
        }
        openSessionSubs.removeAll()
    }

    /// T4: unsubscribe one open remote session (`.unsubscribe` to the host) and finish its stream; every
    /// other open remote session is left alone. `closeRemoteSession()` still ends all of them. A key
    /// with no open subscription sends nothing.
    package func closeRemoteSession(_ sessionID: SessionID, on deviceID: String) {
        let key = SessionSubscriptionKey(deviceID: deviceID, sessionID: sessionID)
        guard let continuation = openSessionSubs.removeValue(forKey: key) else { return }
        if let client = liveClients[deviceID] {
            Task { await client.send(.unsubscribe(sessionID)) }
        }
        continuation.finish()
    }

    /// Send user input to a session on a peer Mac (its owner runs it). The result says whether
    /// the input went out: `.noSession` when this device has no connection to `deviceID` right
    /// now (or the connection has no session yet), `.refused` when the input could not be encoded
    /// (an input nested deeper than the wire allows; it is never altered to fit, and it was not
    /// delivered). Only `.sent` means the input was handed to the connection.
    @discardableResult
    public func sendRemoteInput(
        _ input: AgentInput, to sessionID: SessionID, on deviceID: String
    ) async -> SyncClient.SendResult {
        guard let client = liveClients[deviceID] else { return .noSession }
        return await client.send(.sendInput(sessionID, input))
    }

    /// Answer an approval in a peer Mac's session. The result says whether the answer went out:
    /// `.noSession` when this device has no connection to `deviceID` right now, `.refused` when
    /// the answer could not be encoded (an updated input nested deeper than the wire allows;
    /// it is never altered to fit, so the approval must be answered on the host itself). Only
    /// `.sent` may retire the approval card.
    @discardableResult
    public func respondRemoteApproval(
        _ id: ApprovalID, _ decision: Decision, on deviceID: String
    ) async -> SyncClient.SendResult {
        guard let client = liveClients[deviceID] else { return .noSession }
        return await client.send(.approvalRespond(id, decision))
    }

    /// Send any control-scope verb to a peer Mac (mesh session parity): favorite / archive /
    /// delete / interrupt / rename / model / effort / start-chat — the same wire verbs a phone
    /// uses, and mesh Macs grant each other control scope. The owner's `sessionUpdated` /
    /// `sessionList` / `dashboard` broadcasts carry the result back into this Mac's mirrored
    /// presence. The result tells the caller whether the verb went out, so it can surface the
    /// failure instead of pretending the verb landed: `.noSession` when there is no connection
    /// to `deviceID` right now (or the connection has no session yet), `.refused` when the
    /// message could not be encoded (say, an approval answer whose updated input nests deeper
    /// than the wire allows; it is never altered to fit, and `SyncClient` logs the reason).
    /// Only `.sent` means the verb was handed to the connection.
    @discardableResult
    public func sendCommand(
        _ msg: ClientMsg, to deviceID: String
    ) async -> SyncClient.SendResult {
        guard let client = liveClients[deviceID] else { return .noSession }
        return await client.send(msg)
    }

    // MARK: - Live lanes (HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.1, M1)

    /// Route every peer's `laneFrame`s, in order per peer, to `handler`. Replaces any earlier one.
    public func setLaneFrameHandler(_ handler: (@Sendable (LaneFrame, String) async -> Void)?) {
        laneFrameHandler = handler
    }

    /// Whether `deviceID` can serve this device a lane now: connected, it advertised
    /// `canFollowLanes`, and the path is not the relay (lanes never ride it, the mirror rule).
    public func canFollowLanes(on deviceID: String) -> Bool {
        liveClients[deviceID] != nil && peerCapabilities[deviceID]?.canFollowLanes == true
            && presence[deviceID]?.transport != .relay
    }

    /// Whether `deviceID`'s last Welcome advertised `canServeLaneMirrors` (B9 session worktree
    /// mirrors), kept while it is away, and its path is not the relay (lanes never ride it, as
    /// in `canFollowLanes(on:)`): false over the relay. Nil when no Welcome of it is held.
    public func canServeLaneMirrors(on deviceID: String) -> Bool? {
        peerCapabilities[deviceID].map {
            $0.canFollowLanes && $0.canServeLaneMirrors && presence[deviceID]?.transport != .relay
        }
    }

    /// Whether `deviceID`'s last Welcome advertised `canShareState` (the shared project settings
    /// live view, Track S), kept while it is away. Nil when no Welcome of it is held.
    public func canShareState(on deviceID: String) -> Bool? {
        peerCapabilities[deviceID]?.canShareState
    }

    /// Attach to, re-attach to, or stop a lane `deviceID` writes. False when the peer cannot serve
    /// lanes now (`canFollowLanes(on:)`), so nothing was sent.
    @discardableResult
    public func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool {
        guard canFollowLanes(on: deviceID), let client = liveClients[deviceID] else { return false }
        await client.send(.laneFollow(request))
        return true
    }

    /// Ack a lane `deviceID` streams to this device.
    @discardableResult
    public func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool {
        guard canFollowLanes(on: deviceID), let client = liveClients[deviceID] else { return false }
        await client.send(.laneAck(ack))
        return true
    }

    /// B9 W4: whether `deviceID` takes an in-place lane role switch now: it can serve this device
    /// a lane (`canFollowLanes(on:)`, so never over the relay) and its last Welcome advertised
    /// `canSwitchLaneRoles`.
    public func canSwitchLaneRoles(on deviceID: String) -> Bool {
        canFollowLanes(on: deviceID) && peerCapabilities[deviceID]?.canSwitchLaneRoles == true
    }

    /// B9 W4: announce an in-place role switch on a lane `deviceID` writes. False when the peer
    /// does not take one now (`canSwitchLaneRoles(on:)`), so nothing was sent.
    @discardableResult
    public func sendLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, to deviceID: String) async -> Bool {
        guard canSwitchLaneRoles(on: deviceID), let client = liveClients[deviceID] else {
            return false
        }
        await client.send(.laneRoleSwitch(roleSwitch))
        return true
    }

    private func routeLaneFrame(_ frame: LaneFrame, from deviceID: String, client: SyncClient) async {
        // A frame still draining from a connection this peer already replaced is stale.
        guard liveClients[deviceID] === client else { return }
        await laneFrameHandler?(frame, deviceID)
    }

    /// Re-read the store and start/stop per-peer dial loops to match it. Call after anything
    /// that changes the peer table (pairing, revoking, an inbound mac pairing to our host).
    public func reconcile() async {
        guard running else { return }
        let records = await store.all()
        var dialable: Set<String> = []
        var guests: Set<String> = []
        for record in records {
            guard isDialable(record) else {
                if record.isGuest { guests.insert(record.deviceID) }
                // G4: a guest the kind-and-capability rule alone would have dialed.
                if record.isGuest, record.kind.canOwnSessions, record.capabilities.canHost {
                    GuestServingPolicy.logNotDialing(deviceID: record.deviceID, kind: record.kind)
                }
                continue
            }
            dialable.insert(record.deviceID)
            if presence[record.deviceID] == nil {
                presence[record.deviceID] = PeerPresence(
                    deviceID: record.deviceID, label: record.label, kind: record.kind,
                    hydrangeaStorage: record.wireObservation?.hydrangeaStorage)
            }
            if loops[record.deviceID] == nil {
                let id = record.deviceID
                loops[id] = Task { await self.manage(deviceID: id) }
            }
        }
        for (id, task) in loops where !dialable.contains(id) {
            task.cancel()
            loops[id] = nil
            presence[id] = nil
            // A pin that became a guest (T3-9) loses its live session now, not at its next event.
            if guests.contains(id), let client = liveClients[id] {
                Task { await client.disconnect() }
            }
        }
        publish()
    }

    /// The one dial rule (tenancy plan §7.1, F8): a pin is dialed only when it is a member whose kind can own sessions
    /// and that can host. Trust decides, not kind: a guest is never dialed, whatever kind it declares and whatever
    /// capabilities it was pinned with. Never this device itself. `reconcile` starts loops by it and `manage` stops a
    /// running loop by it, so a pin that becomes a guest (T3-9) stops being dialed.
    private func isDialable(_ record: PairedDevice) -> Bool {
        guard record.deviceID != config.deviceID else { return false }
        guard !record.isGuest else { return false }
        return record.kind.canOwnSessions && record.capabilities.canHost
    }

    // MARK: - Pairing (the joining Mac's side of "Pair another Mac…")

    /// Pair this Mac to a sibling by its pasted `nucleic://pair?d=…` code (the same payload
    /// the QR encodes). Dials the code's hints, runs the XXpsk0 handshake, waits for the
    /// accepting Mac's user to confirm, pins the peer, and starts managing the connection.
    ///
    /// `requestedGrants` rides the pairing `Hello` for a device pairing as a guest (tenancy plan
    /// §4); nil sends no key. With `requireGuestHolder`, a host whose `Welcome` lacks
    /// `canHoldGuests` is refused with `PeerPairError.hostCannotHoldGuests` before anything is
    /// stored here.
    @discardableResult
    public func pair(
        with pastedCode: String, requestedGrants: [DeviceGrant]? = nil,
        requireGuestHolder: Bool = false
    ) async throws -> PeerPresence {
        let trimmed = pastedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payload = try? PairingPayload(qrString: trimmed) else {
            throw PeerPairError.invalidCode
        }
        guard payload.hostStaticKey != identity.staticPublicKey else {
            throw PeerPairError.selfPairing
        }
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: payload.hostStaticKey)
        let rendezvousHostID = DeviceIdentity.hostID(ofStaticKey: payload.hostStaticKey)
        let rendezvousContext: HydrangeaRendezvousDiscovery.Context?
        if let token = payload.relayMembershipToken, !token.isEmpty,
           let signingKey = payload.hostSigningPublicKey, signingKey.count == 32
        {
            rendezvousContext = .init(
                hostID: rendezvousHostID,
                membershipToken: token,
                relayURL: payload.relayURL,
                signingPublicKey: signingKey)
        } else {
            rendezvousContext = nil
        }
        await rendezvousDiscovery?.setContext(rendezvousContext, forFingerprint: fingerprint)
        let discovered = await discovery?.endpoints(forFingerprint: fingerprint) ?? []
        let endpoints = candidatePlanner.candidates(
            explicitOrPersisted: Self.endpoints(fromPayload: payload),
            liveDiscovered: discovered,
            purpose: .pair)
        guard !endpoints.isEmpty else {
            // Relay codes are dialable now, so an empty set means either a transport this
            // build doesn't know at all (unknown future hint) or a code with no usable hints
            // (e.g. a relay room advertised without a membership token).
            if payload.transportHint == nil { throw PeerPairError.unsupportedTransport }
            throw PeerPairError.noEndpoints
        }

        let temporaryClient = PeerPairingClientBox()
        let ceremonyTimeout = candidatePlanner.deadlines.pairCeremony
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: PeerPresence.self) { group in
                group.addTask {
                    try await self.pairAcrossCandidates(
                        payload: payload, endpoints: endpoints,
                        temporaryClient: temporaryClient,
                        requestedGrants: requestedGrants,
                        requireGuestHolder: requireGuestHolder)
                }
                group.addTask {
                    try await Task.sleep(for: ceremonyTimeout)
                    temporaryClient.disconnectCurrent()
                    throw PeerPairError.pairingWindowExpired
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw PeerPairError.unreachable
                }
                return result
            }
        } onCancel: {
            temporaryClient.disconnectCurrent()
        }
    }

    private func pairAcrossCandidates(
        payload: PairingPayload,
        endpoints: [PeerEndpoint],
        temporaryClient: PeerPairingClientBox,
        requestedGrants: [DeviceGrant]? = nil,
        requireGuestHolder: Bool = false
    ) async throws -> PeerPresence {
        // Only an authenticated host decline or a channel mismatch is ceremony-terminal.
        // Connect failures, bare closes, authentication failures, and an authenticated busy
        // response are candidate-local and fall through after this endpoint's optional v1 retry.
        var terminalError: PeerPairError?
        var retryableError: PeerPairError?
        dialLoop: for endpoint in endpoints {
            // As in `manage()`: offer this build's outbound dialect, then re-run the ceremony
            // once at v1 against this same endpoint if the peer answered like a host that
            // predates dialect negotiation (§7.2).
            var attemptVersion = config.outboundProtocolVersion
            attemptLoop: while true {
                try Task.checkCancellation()
                let channel: any FrameChannel
                do {
                    channel = try await dialWithDeadline(endpoint)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue dialLoop
                }
                if Task.isCancelled {
                    channel.close()
                    throw CancellationError()
                }
                let client = SyncClient(
                    channel: channel, identity: identity,
                    hostStaticKey: payload.hostStaticKey,
                    mode: .pair(secret: payload.pairingSecret),
                    deviceID: config.deviceID, deviceLabel: config.deviceLabel,
                    scopeClaim: .control,
                    releaseChannel: config.releaseChannel,
                    deviceKind: config.selfKind.rawValue,
                    clientCaps: config.clientCaps(
                        hydrangeaStorage: await storageAdvertisement()),
                    addresses: localAddresses,
                    protocolVersion: attemptVersion,
                    requestedGrants: requestedGrants)
                temporaryClient.install(client)
                if Task.isCancelled {
                    await client.disconnect()
                    throw CancellationError()
                }
                let events = await client.start()
                // Bound the handshake+confirm wait for each candidate. The whole ceremony is
                // independently bounded by `pair(with:)` so many candidates cannot serially
                // outlive the accepting node's approval window.
                let deadline = Task { [weak client] in
                    try? await Task.sleep(for: candidatePlanner.deadlines.pairHandshake)
                    if !Task.isCancelled { await client?.disconnect() }
                }
                defer {
                    deadline.cancel()
                    temporaryClient.clear(client)
                }
                eventLoop: for await event in events {
                    try Task.checkCancellation()
                    switch event {
                    case .ready(let welcome):
                        // A guest pairing must not land on a host that would hold it as a
                        // member: refuse before `pin` stores anything (tenancy plan §3.5.7).
                        // Since T3 the host must enforce the guest rules, not only hold guests
                        // (N9): a 1042 Mac advertises `canHoldGuests` and pins the joiner as a
                        // member through its old alert.
                        if requireGuestHolder, !welcome.capabilities.canEnforceGuests {
                            await client.disconnect()
                            throw PeerPairError.hostCannotHoldGuests
                        }
                        // T3-8 (owner decision v): pasting a code chooses to join a Mac or a
                        // runner. A Mac pins nothing for a host that declares any other kind; that
                        // device must meet the pairing sheet, so it pairs from its own side. A
                        // joiner of another kind (a `hydrangead` pairing as `headless`) is
                        // unchanged.
                        if config.selfKind == .mac, welcome.kind != .mac, welcome.kind != .cloud {
                            let hostID = await client.hostKey()
                                .map(DeviceIdentity.hostID(ofStaticKey:))
                                ?? DeviceIdentity.hostID(ofStaticKey: payload.hostStaticKey)
                            GuestServingPolicy.logRefusedToJoin(
                                deviceID: hostID, kind: welcome.kind)  // G15
                            await client.disconnect()
                            throw PeerPairError.declined(
                                "This device declares itself \(welcome.kind.rawValue), not a Mac or a "
                                    + "runner. Pair it from its own side (hydrangead pair --code).")
                        }
                        let record = try await pin(
                            welcome: welcome, client: client, payload: payload)
                        // The host held us as a guest: keep the grant so we know our rights.
                        await deliverReceivedGrant(
                            welcome.grant, from: record.deviceID,
                            signingKey: record.signingPublicKey)
                        // Once `pin` returns persistence won the cancellation race. Finish the
                        // old generation's pairing wholly, then let its owner drain us before
                        // opening another store actor over the same durable path.
                        await client.disconnect()
                        await reconcile()
                        return presence[record.deviceID]
                            ?? PeerPresence(deviceID: record.deviceID, label: record.label)
                    case .wireError(let wire):
                        if let terminal = Self.terminalPairingError(for: wire) {
                            terminalError = terminal
                        } else if let retryable = Self.retryablePairingError(for: wire) {
                            retryableError = retryable
                        }
                        await client.disconnect()
                        break eventLoop
                    default:
                        break
                    }
                }
                try Task.checkCancellation()
                // A terminal authenticated decision must survive this compatibility branch even
                // if the set of version-retry signals broadens in the future.
                if await client.shouldRetryAtLegacyVersion() {
                    guard terminalError == nil else { break dialLoop }
                    attemptVersion = SyncProtocol.legacyVersion
                    continue attemptLoop
                }
                if terminalError != nil { break dialLoop }
                continue dialLoop
            }
        }
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        if let retryableError { throw retryableError }
        throw PeerPairError.unreachable
    }

    /// Forget a peer Mac: stop dialing it and drop its pin. (Its record of *us* survives on
    /// the other side; its dials will fail our host's pin check once we also revoke there.)
    public func unpair(_ deviceID: String) async {
        // Fail closed durably before the best-effort network revoke can stall.
        await store.remove(deviceID)
        await reconcile()
        await config.revokeRelayMembership?(deviceID)
    }

    /// Persist the freshly-authenticated peer from a successful pairing welcome.
    private func pin(
        welcome: Welcome, client: SyncClient, payload: PairingPayload
    ) async throws -> PairedDevice {
        let pinnedKey = await client.hostKey() ?? payload.hostStaticKey
        let deviceID = DeviceIdentity.hostID(ofStaticKey: pinnedKey)
        let payloadSigningKey = payload.hostSigningPublicKey
        let welcomeSigningKey = welcome.host.signingPublicKey
        if payloadSigningKey?.count != nil, payloadSigningKey?.count != 32 {
            throw PeerPairError.signingKeyMismatch
        }
        if welcomeSigningKey?.count != nil, welcomeSigningKey?.count != 32 {
            throw PeerPairError.signingKeyMismatch
        }
        if let payloadSigningKey, let welcomeSigningKey,
           payloadSigningKey != welcomeSigningKey
        {
            throw PeerPairError.signingKeyMismatch
        }
        let signingPublicKey = payloadSigningKey ?? welcomeSigningKey
        let now = Date()
        let bootstrapAddresses = Self.addresses(fromPayload: payload)
        let addresses = welcome.addresses.map { bootstrapAddresses.merged(with: $0) }
            ?? bootstrapAddresses
        // `scope` is what *we* grant the peer when it dials us back (mutual control between
        // Macs); what it granted us rides in presence, not the store.
        let record = PairedDevice(
            deviceID: deviceID, label: welcome.host.hostName, staticPublicKey: pinnedKey,
            signingPublicKey: signingPublicKey,
            scope: .control, pairedAt: now, lastSeenAt: now,
            // Pin the kind the host declared (`.cloud` for a runner); an older host that omits
            // `hostKind` decodes as `.mac`, preserving today's behavior.
            kind: welcome.kind, capabilities: .hostAndAgents, addresses: addresses,
            // Seed the relay bootstrap from the pairing code so `manage()` can dial this peer over
            // the relay on its very first reconnect. Critical for a relay-only peer (a Hydrangea
            // Cloud runner has no LAN/tailnet address): without it the reconnect loop finds zero
            // endpoints and never connects, and the per-device `HostMsg.relayMembership` that would
            // seed the token is only pushed *on* a live connection — a chicken-and-egg that strands
            // the runner paired-but-never-connected, so mesh dispatch never sees it and the chat
            // parks forever. That push refreshes this token (bound to our real id) once we're up.
            relayMembershipToken: payload.relayMembershipToken, relayURL: payload.relayURL,
            // Seed the fleet-gate record at pairing rather than waiting for the first reconnect,
            // so a peer paired once and never dialed again is still counted (§7.1.1). This is the
            // one site that otherwise discards the received `WireCapabilities` wholesale.
            wireObservation: Self.observation(from: welcome, at: now))
        // This is the persistence race boundary used by HydrangeaNode teardown. Cancellation
        // before it writes no pin; cancellation after it starts lets this old generation finish.
        try Task.checkCancellation()
        await store.upsert(record)
        peerCapabilities[deviceID] = welcome.capabilities
        var current = presence[deviceID] ?? PeerPresence(deviceID: deviceID, label: record.label)
        current.label = record.label
        current.grantedScope = welcome.grantedScope
        current.hydrangeaStorage = welcome.capabilities.hydrangeaStorage
        presence[deviceID] = current
        publish()
        return record
    }

    // MARK: - Per-peer connection management

    /// Told the device ID each time an outbound session to that peer ends (one that reached its
    /// welcome). It says nothing about the peer's inbound connection to this host.
    private var peerDisconnectedHandler: (@Sendable (String) async -> Void)?

    /// Installs the outbound-disconnect hook. Replaces any earlier one.
    public func setPeerDisconnectedHandler(_ handler: (@Sendable (String) async -> Void)?) {
        peerDisconnectedHandler = handler
    }

    // MARK: Dial failures

    /// One peer's unbroken run of failed redials: the failure published on its presence, and the
    /// bookkeeping behind its rate-limited log. Dropped, with one log line, when a session lands.
    private struct DialStreak {
        var failure: PeerDialFailure
        let startedAt: ContinuousClock.Instant
        var limiter = PeerDialLogLimiter()
    }

    private var dialStreaks: [String: DialStreak] = [:]
    /// When each peer's current outbound session got its welcome; the redial loop reads it once the
    /// session ends to tell a short session from a stable one (`PeerRedialDamping`).
    private var sessionReadyAt: [String: ContinuousClock.Instant] = [:]
    /// The endpoint that most recently produced a welcome for each peer: first in every budgeted
    /// cycle after a failure (`PeerRedialDamping.budgeted`).
    private var welcomedEndpoint: [String: PeerEndpoint] = [:]
    /// Where each peer's rotation through its LAN addresses resumes, so a down peer's stale
    /// addresses are all tried across cycles instead of the same few every time.
    private var endpointCursor: [String: Int] = [:]
    private var dialLog: @Sendable (String) -> Void = { message in
        peerDialLogger.notice("\(message, privacy: .public)")
    }

    /// Redirects the dial-failure log lines (tests); production writes them to `mesh-dial`.
    func setDialLog(_ log: @escaping @Sendable (String) -> Void) { dialLog = log }

    /// `dialWithDeadline`, but a failure is recorded against the peer — which endpoint, and why —
    /// instead of vanishing. Nil still means "try the next candidate"; the backoff is the caller's.
    private func dialRecordingFailure(
        _ endpoint: PeerEndpoint, deviceID: String
    ) async -> (any FrameChannel)? {
        do {
            return try await dialWithDeadline(endpoint)
        } catch {
            // A cancelled loop (unpair, stop) failed nothing; it is just being torn down.
            if !Task.isCancelled {
                noteDialFailure(deviceID: deviceID, endpoint: endpoint, error: error)
            }
            return nil
        }
    }

    /// Fold one failed attempt into the peer's streak and log it, rate-limited. Returns the
    /// failure to publish on the presence.
    @discardableResult
    private func noteDialFailure(
        deviceID: String, endpoint: PeerEndpoint?, error: (any Error)? = nil,
        reason: PeerDialFailure.Reason? = nil
    ) -> PeerDialFailure? {
        guard !Task.isCancelled else { return dialStreaks[deviceID]?.failure }
        let wall = Date()
        let instant = ContinuousClock.now
        let classified = error.map(PeerDialFailure.classify)
        let failure = PeerDialFailure(
            reason: reason ?? classified?.reason ?? .other,
            endpoint: endpoint?.dialDescription,
            errnoCode: classified?.errnoCode,
            errorDomain: classified?.errorDomain,
            errorCode: classified?.errorCode,
            attempts: (dialStreaks[deviceID]?.failure.attempts ?? 0) + 1,
            firstFailureAt: dialStreaks[deviceID]?.failure.firstFailureAt ?? wall,
            lastAttemptAt: wall)
        var streak = dialStreaks[deviceID]
            ?? DialStreak(failure: failure, startedAt: instant)
        streak.failure = failure
        let skipped = streak.limiter.admit(at: instant)
        dialStreaks[deviceID] = streak
        if let skipped {
            dialLog(failure.logLine(peer: deviceID, suppressed: skipped))
        }
        return failure
    }

    /// A session was established: close the peer's streak with one line saying how long it took.
    private func noteReconnected(deviceID: String) {
        guard let streak = dialStreaks.removeValue(forKey: deviceID) else { return }
        let seconds = Int((ContinuousClock.now - streak.startedAt).components.seconds)
        var line =
            "peer \(PeerDialFailure.shortID(deviceID)) reconnected after "
            + "\(streak.failure.attempts) attempts, \(seconds) s"
        if streak.limiter.suppressed > 0 {
            line += " (\(streak.limiter.suppressed) failures were not logged)"
        }
        dialLog(line)
    }

    /// One peer's dial-forever loop. The shared planner prefers live/persisted LAN, then Tailnet,
    /// then Relay. A Relay session still runs the existing post-connect LAN/STUN optimization.
    private func manage(deviceID: String) async {
        var consecutiveFailures = 0
        // Set while short sessions are being counted as failures, so the damping logs once per
        // run of them rather than once per redial.
        var damping = false
        // The `redialResetEpoch` the counter above was last reset at.
        var seenResetEpoch = redialResetEpoch
        // When the last live session ended, while its rows are still being held for the redial.
        var heldSince: ContinuousClock.Instant?
        while running, !Task.isCancelled {
            // A reset that landed during the last sleep: this cycle is a fresh start (whole
            // candidate list), not a budgeted retry.
            if redialResetEpoch != seenResetEpoch {
                seenResetEpoch = redialResetEpoch
                consecutiveFailures = 0
                damping = false
            }
            // The same rule as `reconcile` (`isDialable`): a pin that became a guest, or lost what
            // made it dialable, stops its loop here.
            guard let record = await store.device(deviceID), isDialable(record) else { return }

            let persistedEndpoints = Self.endpoints(for: record.addresses)
            var liveEndpoints: [PeerEndpoint] = []
            // Live discovery first: every fingerprint-matched local/routed service beats persisted
            // `lanHint` data. These addresses remain routing-only until Noise authenticates them.
            if let discovery {
                let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: record.staticPublicKey)
                let rendezvousContext: HydrangeaRendezvousDiscovery.Context?
                if let token = record.relayMembershipToken, !token.isEmpty,
                   let signingKey = record.signingPublicKey, signingKey.count == 32
                {
                    rendezvousContext = .init(
                        hostID: DeviceIdentity.hostID(ofStaticKey: record.staticPublicKey),
                        membershipToken: token,
                        relayURL: record.relayURL,
                        signingPublicKey: signingKey)
                } else {
                    rendezvousContext = nil
                }
                await rendezvousDiscovery?.setContext(
                    rendezvousContext, forFingerprint: fingerprint)
                liveEndpoints.append(contentsOf:
                    await discovery.endpoints(forFingerprint: fingerprint))
            }
            var persistedAndRelay = persistedEndpoints
            if let token = record.relayMembershipToken {
                persistedAndRelay.append(
                    .relay(baseURLString: record.relayURL, membershipToken: token))
            }
            var endpoints = candidatePlanner.candidates(
                explicitOrPersisted: persistedAndRelay,
                liveDiscovered: liveEndpoints,
                purpose: .reconnect)
            let lanEndpoints = endpoints.filter { $0.transport == .lan }
            // A LAN probe succeeded on the preceding Relay session. Try the proven endpoint before
            // Relay exactly once; if its authenticated session fails, Relay is the next candidate.
            if let promoted = promotedLANEndpoints.removeValue(forKey: deviceID) {
                endpoints.removeAll { $0 == promoted }
                endpoints.insert(promoted, at: 0)
                skipLANOptimization.insert(deviceID)
            }
            // After a failed cycle a down peer costs a bounded slice of its candidates per cycle,
            // not every stale address in series (canary 1032: 13 dead LAN addresses at 4 s each
            // made a 62 s cycle and 17 counted attempts). `lanEndpoints` above stays whole, since
            // the relay session's LAN optimization probes those on its own.
            if consecutiveFailures > 0 {
                let budgeted = PeerRedialDamping.budgeted(
                    endpoints, welcomed: welcomedEndpoint[deviceID],
                    cursor: endpointCursor[deviceID] ?? 0,
                    budget: PeerRedialDamping.budget(afterFailedCycles: consecutiveFailures))
                endpoints = budgeted.endpoints
                endpointCursor[deviceID] = budgeted.cursor
            }
            guard !endpoints.isEmpty else {
                let failure = noteDialFailure(deviceID: deviceID, endpoint: nil, reason: .noAddress)
                setPresence(deviceID) {
                    $0.connected = false
                    $0.transport = nil
                    $0.lastError = "No known addresses yet — connect it to this Mac once, or re-pair."
                    $0.dialFailure = failure
                }
                try? await Task.sleep(for: config.idleRecheckDelay)
                continue
            }

            var sawSession = false
            dialLoop: for endpoint in endpoints {
                // Offer this build's outbound dialect, then redial this same endpoint once at v1
                // if the peer answered the way a host that predates dialect negotiation does
                // (§7.2). Dormant while `outboundProtocolVersion` is v1: the guard below can only
                // be true for an attempt that offered better than v1.
                var attemptVersion = config.outboundProtocolVersion
                while true {
                    guard let dialed = await dialRecordingFailure(endpoint, deviceID: deviceID)
                    else { continue dialLoop }
                    // Relay sessions ride the multipath mux (Hydrangea direct, SYNC §3.3) so a
                    // background hole punch can migrate their frames off the relay. Passthrough
                    // until armed at `.ready`, so a non-upgrading session is byte-identical.
                    var channel: any FrameChannel = dialed
                    var mux: MultipathFrameChannel?
                    if endpoint.transport == .relay, config.directEnabled {
                        let wrapped = MultipathFrameChannel(primary: dialed)
                        channel = wrapped
                        mux = wrapped
                    }
                    // Every connection and transport to this device charges one shared outbound
                    // allowance (256 MiB per peer, 1 GiB per process); the mux forwards to its legs.
                    channel.bindOutboundAccount(OutboundByteBudget.process.account(peer: deviceID))
                    let client = SyncClient(
                        channel: channel, identity: identity,
                        hostStaticKey: record.staticPublicKey,
                        mode: .reconnect,
                        deviceID: config.deviceID, deviceLabel: config.deviceLabel,
                        scopeClaim: .control,
                        releaseChannel: config.releaseChannel,
                        deviceKind: config.selfKind.rawValue,
                        clientCaps: config.clientCaps(
                            hydrangeaStorage: await storageAdvertisement()),
                        addresses: localAddresses,
                        protocolVersion: attemptVersion)
                    if await consume(
                        client: client, deviceID: deviceID, transport: endpoint.transport, mux: mux,
                        lanEndpoints: endpoint.transport == .relay ? lanEndpoints : [])
                    {
                        sawSession = true
                        welcomedEndpoint[deviceID] = endpoint
                        break dialLoop  // session lived and died; restart the candidate list fresh
                    }
                    guard await client.shouldRetryAtLegacyVersion() else {
                        // Connected, but no session came of it (dead port behind a live host, a
                        // revoked pin): still a failed attempt, recorded against this endpoint.
                        noteDialFailure(
                            deviceID: deviceID, endpoint: endpoint, reason: .sessionFailed)
                        continue dialLoop
                    }
                    attemptVersion = SyncProtocol.legacyVersion
                }
            }

            // Check cancellation *before* touching presence — a cancelled loop (unpair,
            // stop) must not resurrect the entry reconcile() just removed.
            if Task.isCancelled || !running { return }
            // A session that just ended keeps its last-known sessions and dashboard on the
            // (now disconnected) presence for `disconnectRetention`: the peer usually redials in
            // seconds, and a viewer that dropped its chats at once showed a flash of "gone" for
            // every transport blip. After the window they leave the mesh view and the union's stats.
            let now = ContinuousClock.now
            if sawSession {
                heldSince = now
                // Outbound only: the inbound `SyncHost` connection from the same device may live
                // on, so the node keys nothing that frees bytes on this alone.
                if let peerDisconnectedHandler {
                    Task { await peerDisconnectedHandler(deviceID) }
                }
            }
            let holding = heldSince.map { now - $0 < config.disconnectRetention } ?? false
            let failure = dialStreaks[deviceID]?.failure
            setPresence(deviceID) {
                $0.connected = false
                $0.transport = nil
                $0.dialFailure = failure
                $0.sessionListReceived = false
                $0.dashboardReceived = false
                if !holding {
                    $0.sessions = []
                    $0.dashboard = nil
                }
            }
            if !holding { heldSince = nil }
            let sessionLived = sawSession
                ? sessionReadyAt.removeValue(forKey: deviceID).map { now - $0 } : nil
            // A wake or a network change since the last pass: what failed before says nothing
            // about the new path, so the backoff starts over.
            if redialResetEpoch != seenResetEpoch {
                seenResetEpoch = redialResetEpoch
                consecutiveFailures = 0
                damping = false
            }
            consecutiveFailures = PeerRedialDamping.consecutiveFailures(
                after: consecutiveFailures, sessionLived: sessionLived)
            let delay = PeerRedialDamping.delay(
                consecutiveFailures: consecutiveFailures, cap: config.maxReconnectDelay,
                jitter: redialJitterSource())
            if PeerRedialDamping.isShortSession(sessionLived), !damping, let sessionLived {
                damping = true
                dialLog(
                    "peer \(PeerDialFailure.shortID(deviceID)) session ended "
                        + "\(sessionLived.components.seconds) s after its welcome, under "
                        + "\(PeerRedialDamping.stableSessionThreshold.components.seconds) s: "
                        + "counting short sessions as failed dials, next redial in \(delay)")
            } else if consecutiveFailures == 0 {
                damping = false
            }
            // The backoff is unchanged; a retention window that lapses inside it clears the held
            // rows at the window's end rather than at the next redial.
            if holding, let since = heldSince {
                let remaining = max(config.disconnectRetention - (ContinuousClock.now - since), .zero)
                if remaining < delay {
                    // Interrupted (a wake, a network change): redial now, rows still held.
                    guard await redialBackoff(deviceID, remaining, epoch: seenResetEpoch)
                    else { continue }
                    if Task.isCancelled || !running { return }
                    setPresence(deviceID) {
                        guard !$0.connected else { return }
                        $0.sessions = []
                        $0.dashboard = nil
                        $0.sessionListReceived = false
                        $0.dashboardReceived = false
                    }
                    heldSince = nil
                    await redialBackoff(deviceID, delay - remaining, epoch: seenResetEpoch)
                    continue
                }
            }
            await redialBackoff(deviceID, delay, epoch: seenResetEpoch)
        }
    }

    /// Bumped by `networkPathChanged` and `refreshAfterWake`: every redial loop's failure count
    /// starts over and its backoff sleep ends at once. Nothing else zeroes a count but a session
    /// that lived (`PeerRedialDamping.consecutiveFailures`).
    private var redialResetEpoch = 0
    /// The backoff sleep each redial loop is in, cancelled by a reset.
    private var redialSleepers: [String: Task<Void, Never>] = [:]
    /// When a reset last took effect; a path change inside `PeerRedialDamping.pathResetFloor` of it
    /// is ignored, so a flapping interface cannot hold every loop at its first, shortest delay.
    private var lastRedialReset: ContinuousClock.Instant?
    /// Uniform in [0, 1): the jitter source for the redial delay. Tests pin it.
    private var redialJitterSource: @Sendable () -> Double = { Double.random(in: 0..<1) }

    /// The peers whose redial loop is in its backoff sleep. Read by tests.
    var redialBackoffSleeping: [String] { redialSleepers.keys.sorted() }

    /// Pins the redial delay's jitter (tests); production draws it at random.
    func setRedialJitterSource(_ source: @escaping @Sendable () -> Double) {
        redialJitterSource = source
    }

    /// `force` is a wake; a network path change is `force: false` and is dropped when a reset took
    /// effect less than `PeerRedialDamping.pathResetFloor` ago.
    private func resetRedialBackoff(force: Bool) {
        let now = ContinuousClock.now
        if !force, let last = lastRedialReset, now - last < PeerRedialDamping.pathResetFloor {
            return
        }
        lastRedialReset = now
        redialResetEpoch += 1
        for sleeper in redialSleepers.values { sleeper.cancel() }
        redialSleepers.removeAll()
    }

    /// Sleeps `duration` unless a reset lands first (or already landed since `epoch`). Returns
    /// whether the whole duration elapsed.
    @discardableResult
    private func redialBackoff(_ deviceID: String, _ duration: Duration, epoch: Int) async -> Bool {
        guard redialResetEpoch == epoch else { return false }
        let sleeper = Task<Void, Never> { try? await Task.sleep(for: duration) }
        redialSleepers[deviceID]?.cancel()
        redialSleepers[deviceID] = sleeper
        await withTaskCancellationHandler {
            await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
        if redialSleepers[deviceID] == sleeper { redialSleepers[deviceID] = nil }
        return redialResetEpoch == epoch
    }

    /// Run one established channel to completion. Returns whether a welcome ever arrived —
    /// a false return means this endpoint never yielded a session (dead port, revoked pin).
    private func consume(
        client: SyncClient, deviceID: String, transport: SyncTransportHint,
        mux: MultipathFrameChannel? = nil, lanEndpoints: [PeerEndpoint] = []
    ) async -> Bool {
        var becameReady = false
        // Direct-path upgrade plumbing (Hydrangea direct, SYNC §3.3): the driver task runs
        // beside this event loop; host replies route to it through the box.
        var directBox: DirectReplyBox?
        var directTask: Task<Void, Never>?
        var optimizationTask: Task<Void, Never>?
        var heartbeatSampler: PathHeartbeatSampler?
        // Bridged direct: this connection's bridge plumbing, torn down with it.
        var bridgeTable: BridgeStreamTable?
        var bridgeBox: BridgeOfferReplyBox?
        var directTrigger: DirectUpgradeTrigger?
        let events = await client.start()
        // `SyncClient` has no handshake/hello deadline — a connected-but-silent host would block
        // `for await` forever. Disconnect if no welcome lands in time; the stream then ends and
        // the manage loop backs off and redials (or tries the next candidate).
        let deadline = Task { [weak client] in
            try? await Task.sleep(for: candidatePlanner.deadlines.reconnectHandshake)
            if !Task.isCancelled { await client?.disconnect() }
        }
        eventLoop: for await event in events {
            if Task.isCancelled { await client.disconnect() }
            switch event {
            case .ready(let welcome):
                deadline.cancel()
                // Backstop (tenancy plan §7.1, table F, critic): a host pinned here as a guest is
                // never dialed (`isDialable`); should a session reach its welcome anyway, it is
                // closed before any other arm can act on what that host sends (credential
                // revocations, pool credentials, intelligence requests, casts, reverts, lock pushes).
                if let pin = await store.device(deviceID), pin.isGuest {
                    GuestServingPolicy.logNotDialing(deviceID: deviceID, kind: pin.kind)  // G4
                    await client.disconnect()
                    break eventLoop
                }
                guard await refreshRecord(deviceID: deviceID, welcome: welcome) else {
                    await client.disconnect()
                    break eventLoop
                }
                becameReady = true
                sessionReadyAt[deviceID] = ContinuousClock.now
                noteReconnected(deviceID: deviceID)
                liveClients[deviceID] = client
                peerCapabilities[deviceID] = welcome.capabilities
                peerWireDialects[deviceID] = HydrangeaWireDialect(
                    protocolVersion: welcome.protocolVersion)
                // A host that holds this device as a guest restates its grant on every welcome,
                // so a newer revision issued while we were away arrives here.
                await deliverReceivedGrant(
                    welcome.grant, from: deviceID,
                    signingKey: await store.device(deviceID)?.signingPublicKey)
                if welcome.capabilities.canFollowLanes {
                    await client.setLaneFrameSink { [weak self, weak client] frame in
                        guard let client else { return }
                        await self?.routeLaneFrame(frame, from: deviceID, client: client)
                    }
                }
                if let mux { sessionMuxes[deviceID] = mux } else { sessionMuxes[deviceID] = nil }
                if config.bridgeEnabled, welcome.capabilities.canBridge {
                    let table = BridgeStreamTable(bridgeDeviceID: deviceID) { [weak client] msg in
                        await client?.send(msg)
                    }
                    let box = BridgeOfferReplyBox()
                    bridgeTable = table
                    bridgeBox = box
                    bridgeTables[deviceID] = table
                    bridgeOfferBoxes[deviceID] = box
                    await client.setBridgeSink { event in
                        if case .offerReply(let reply) = event {
                            box.deliver(reply)
                        } else {
                            await table.handle(event)
                        }
                    }
                }
                setPresence(deviceID) {
                    $0.label = welcome.host.hostName
                    $0.connected = true
                    $0.sessionListReceived = false
                    $0.dashboardReceived = false
                    $0.canSyncTranscripts = welcome.capabilities.canSyncTranscripts
                    $0.transport = transport
                    $0.grantedScope = welcome.grantedScope
                    $0.appFacets = welcome.host.appFacets
                    $0.canReceiveSessionTransfer = welcome.capabilities.canReceiveSessionTransfer
                    $0.canAcknowledgeDispatch = welcome.capabilities.canAcknowledgeDispatch
                    $0.canTransferOnRequest = welcome.capabilities.canTransferOnRequest
                    $0.canStartChatDirect = welcome.capabilities.canStartChatDirect
                    $0.canStartChatOnRequestingDevice =
                        welcome.capabilities.canStartChatOnRequestingDevice
                    $0.canResolveProcessStall = welcome.capabilities.canResolveProcessStall
                    $0.canSkipToolCall = welcome.capabilities.canSkipToolCall
                    $0.canRevertSession = welcome.capabilities.canRevertSession
                    $0.canStopBackgroundWatches = welcome.capabilities.canStopBackgroundWatches
                    $0.canReleaseLocks = welcome.capabilities.canReleaseLocks
                    $0.canServeTreeApprovals = welcome.capabilities.canServeTreeApprovals
                    $0.canRouteAppMessages = welcome.capabilities.canRouteAppMessages
                    $0.canServeUnifiedProjection = welcome.capabilities.canServeUnifiedProjection
                    $0.canMaterializeProjects = welcome.capabilities.canMaterializeProjects
                    $0.canRouteIntelligence = welcome.capabilities.canRouteIntelligence
                    $0.hydrangeaStorage = welcome.capabilities.hydrangeaStorage
                    $0.lastError = nil
                    $0.dialFailure = nil
                    $0.directOutcome = nil
                }
                noteBridgeCandidateChanged(deviceID)
                if transport == .lan { skipLANOptimization.remove(deviceID) }
                if let heartbeat = pathHeartbeat {
                    heartbeat.hub.setDirect(deviceID, transport == .lan)
                    if transport == .lan, heartbeat.shouldProbe(deviceID) {
                        heartbeatSampler?.stop()
                        let sampler = PathHeartbeatSampler(
                            deviceID: deviceID, interval: heartbeat.interval, hub: heartbeat.hub,
                            now: heartbeat.now, sleep: heartbeat.sleep,
                            sendPing: { [weak client] in await client?.sendHeartbeatPing() })
                        await client.setPongObserver { [weak sampler] rtt in sampler?.pong(rtt: rtt) }
                        sampler.start()
                        heartbeatSampler = sampler
                    }
                }
                // Re-advertise where *we* can be dialed now the session is live: our hello may
                // have carried a stale snapshot (the LAN port binds after startup, so a just-
                // relaunched Mac dials out before it knows its own new port). This is the peer's
                // authoritative source for redialing us, so a fresh address here is what lets it
                // reconnect to us after we restart onto a new ephemeral port.
                if welcome.capabilities.canUpdateAddresses, let addresses = localAddresses {
                    await client.send(.addressUpdate(addresses))
                }
                if welcome.capabilities.canListPeers {
                    await client.send(.listPeers)
                }
                // Mesh "join": push our roster so the peer (and, transitively, everyone) learns the
                // members we know. The peer merges it and pushes its own back (handled below).
                if welcome.capabilities.canSyncRoster {
                    await client.send(.meshRoster(await localMeshRoster(for: deviceID)))
                }
                // Mesh session sync: pull the peer's session list + dashboard. Their `.sessionUpdated`
                // / `.dashboard` broadcasts then keep both live (the host fans them out to every
                // connected client, incl. peers).
                await client.send(.listSessions)
                await client.send(.listDashboard)
                // Credential mesh (HYDRANGEA_RUNNER §6): if the peer ingests sealed credentials
                // (a runner), tell it what we can provide so it knows what to ask for. The peer
                // answers with `credentialNeeded`, which we seal + provision below.
                if welcome.capabilities.canReceiveSealedCredentials,
                   let manifest = await credentialManifest?() {
                    // Vault plan §6.1: no vault descriptor, lease or tombstone to a host without the bit.
                    await client.send(.credentialManifest(
                        welcome.capabilities.canHoldVaultEntries
                            ? manifest : manifest.removingVaultEntryKinds()))
                }
                // Mesh casting: subscribe to the peer's cast feed with cursors covering every
                // origin we hold — the peer serves the gaps (its own casts AND any it mirrors),
                // then live casts flow. This is both the mirror leg and the offline-origin
                // catch-up leg in one subscribe.
                if welcome.capabilities.canCast, let cursors = castCursorProvider {
                    await client.send(.castSubscribe(CastSubscribe(cursors: await cursors())))
                }
                // Hydrangea optimization order: once Relay is live, first see whether this peer is
                // on the LAN. Only when that fails do we start STUN. Both checks run beside the live
                // session; a failed punch needs no recovery because Relay never went away.
                if transport == .relay, optimizationTask == nil {
                    let skipLAN = skipLANOptimization.remove(deviceID) != nil
                    var directUpgrade: (
                        mux: MultipathFrameChannel, box: DirectReplyBox
                    )?
                    if let mux, welcome.capabilities.canDirectConnect, config.directEnabled,
                       let hash = await client.handshakeHash()
                    {
                        mux.arm(bindingKey: MultipathFrameChannel.bindingKey(handshakeHash: hash))
                        mux.onPathChanged = { [weak self] hint in
                            Task { await self?.noteDirectPathChanged(deviceID: deviceID, hint: hint) }
                        }
                        let box = DirectReplyBox()
                        directBox = box
                        directUpgrade = (mux, box)
                    }
                    let dialer = self.dialer
                    let punchEnabled = config.punchEnabled
                    let schedule = config.directRetrySchedule
                    let trigger = DirectUpgradeTrigger()
                    directTrigger = trigger
                    directTriggers[deviceID] = trigger
                    optimizationTask = Task { [weak self, client] in
                        if !skipLAN {
                            for endpoint in lanEndpoints where !Task.isCancelled {
                                if await dialer.isReachable(endpoint) {
                                    await self?.promoteRelaySessionToLAN(
                                        deviceID: deviceID, endpoint: endpoint, client: client)
                                    return
                                }
                            }
                        }
                        guard !Task.isCancelled, let directUpgrade else { return }
                        let upgradeMux = directUpgrade.mux
                        await DirectUpgradeDriver.runForSession(
                            mux: upgradeMux, replies: directUpgrade.box,
                            trigger: trigger, schedule: schedule,
                            send: { msg in await client.send(msg) },
                            fallback: { [weak self] attempt in
                                await self?.bridgeAttempt(
                                    to: deviceID, mux: upgradeMux, attempt: attempt)
                            },
                            punchEnabled: punchEnabled,
                            onOutcome: { [weak self] outcome in
                                Task { await self?.noteDirectOutcome(deviceID: deviceID, outcome) }
                            })
                    }
                    directTask = optimizationTask
                } else if let mux, welcome.capabilities.canDirectConnect, config.directEnabled,
                          directTask == nil, let hash = await client.handshakeHash()
                {
                    mux.arm(bindingKey: MultipathFrameChannel.bindingKey(handshakeHash: hash))
                    mux.onPathChanged = { [weak self] hint in
                        Task { await self?.noteDirectPathChanged(deviceID: deviceID, hint: hint) }
                    }
                    let box = DirectReplyBox()
                    directBox = box
                    // Strong, immutable captures: the task is cancelled and the box finished on
                    // teardown (below), so `run` returns and releases `client` promptly — no leak.
                    let punchEnabled = config.punchEnabled
                    let schedule = config.directRetrySchedule
                    let trigger = DirectUpgradeTrigger()
                    directTrigger = trigger
                    directTriggers[deviceID] = trigger
                    directTask = Task { [weak self, box, mux, client] in
                        await DirectUpgradeDriver.runForSession(
                            mux: mux, replies: box, trigger: trigger, schedule: schedule,
                            send: { msg in await client.send(msg) },
                            fallback: { [weak self] attempt in
                                await self?.bridgeAttempt(to: deviceID, mux: mux, attempt: attempt)
                            },
                            punchEnabled: punchEnabled,
                            onOutcome: { [weak self] outcome in
                                Task { await self?.noteDirectOutcome(deviceID: deviceID, outcome) }
                            })
                    }
                }
            case .credentialNeeded(let need):
                // A runner lacks credentials — seal each kind we hold to its key and provision.
                // Nil provider (no credentials here / feature off) simply doesn't answer.
                //
                // Prefer the authenticated responder: it is told the pin-verified `deviceID` this
                // channel belongs to and the kind *we* pinned for it, so it can refuse a
                // recipient-restricted kind (Hydrangea project keys) that the need alone could
                // claim its way into (slice-4 §3.3). Both facts are only trustworthy once the
                // welcome has cleared the signing-key pin in `refreshRecord`, and the pin is read
                // fresh here so an unpair that just landed is honoured. Without the handler — or
                // before the welcome, or if the pin vanished mid-flight — we fall back to the
                // identity-free responder, which seals no restricted kind.
                //
                // Never to a guest (tenancy plan §7.1, G8), whatever kind it declares: T6 widens
                // recipients by grant. The `.ready` backstop already closed a guest's session; this
                // re-reads the pin in case it became a guest since.
                if let pin = await store.device(deviceID), pin.isGuest {
                    GuestServingPolicy.logNoSeal(deviceID: deviceID)
                    break
                }
                // Vault plan §6.1: the reply carries no vault record to a host without the bit, whichever responder
                // sealed it; read after the responder runs, so a host that reconnected meanwhile is judged as it is now.
                if becameReady, let authenticatedSeal = authenticatedSealCredentials,
                   let pinnedKind = await store.device(deviceID)?.kind
                {
                    if let envelope = await authenticatedSeal(need, deviceID, pinnedKind),
                       let envelope = Self.vaultFiltered(
                           envelope, peerHoldsVaultEntries: peerCapabilities[deviceID]?.canHoldVaultEntries == true)
                    {
                        await client.send(.credentialProvision(envelope))
                    }
                } else if let envelope = await sealCredentials?(need),
                          let envelope = Self.vaultFiltered(
                              envelope,
                              peerHoldsVaultEntries: peerCapabilities[deviceID]?.canHoldVaultEntries == true)
                {
                    await client.send(.credentialProvision(envelope))
                }
            case .credentialUpdate(let envelope):
                // A peer pushed a credential revision, sealed to our key — reconcile into our
                // source of truth (newest wins). Two shapes ride this verb: a runner mirroring a
                // credential its CLI refreshed mid-turn, and a Mac pushing a rotation (or a newly
                // enrolled project key) to a runner.
                //
                // Prefer the authenticated lander, for the same reason as `.credentialNeeded`
                // above: the envelope names no producer, so a kind whose aggregate is keyed by its
                // producer — or restricted to one class of producer, as project keys are to an
                // exact `.mac` (slice-4 §3.2, §6.3) — can only be landed with the pin-verified
                // `deviceID` and the kind *we* pinned for it, read fresh so an unpair that just
                // landed is honoured. Without the handler, or before the welcome cleared the pin,
                // the identity-free lander runs and lands no producer-restricted kind.
                //
                // Track S: a credential from a guest sender is dropped (tenancy plan §3.9, §7.1, G9).
                if let pin = await store.device(deviceID), pin.isGuest {
                    GuestServingPolicy.logDroppedRecords(envelope.records.count, deviceID: deviceID)
                    break
                }
                if becameReady, let authenticatedLand = authenticatedLandCredentialUpdate,
                   let pinnedKind = await store.device(deviceID)?.kind
                {
                    await authenticatedLand(envelope, deviceID, pinnedKind)
                } else {
                    await landCredentialUpdate?(envelope)
                }
                // A project-key push is only delivered once the runner has durably merged it.
                // Re-send the manifest on this same authenticated channel after the landing call;
                // its per-producer revision map is the producer's acknowledgement. A failed or
                // stale landing cannot forge progress because the durable store's clock is what
                // the manifest closure reads.
                if envelope.records.contains(where: {
                    $0.kind == .hydrangeaProjectKeyBundle
                }), let manifest = await credentialManifest?() {
                    // Vault plan §6.1: as in `.ready`, no vault kind to a host without the bit.
                    await client.send(.credentialManifest(
                        peerCapabilities[deviceID]?.canHoldVaultEntries == true
                            ? manifest : manifest.removingVaultEntryKinds()))
                }
            case .credentialRevoked(let tombstones):
                // The peer landed a mesh-wide credential deletion — clear our copy, record the
                // tombstones, and propagate onward (the app's handler no-ops on a replay, so
                // gossip loops terminate).
                await landCredentialRevocation?(tombstones, deviceID)
            case .intelligenceRequest(let request):
                // A runner peer delegated one AFM job here (HYDRANGEA_RUNNER §5). Generate off
                // the event loop — a model call takes seconds and must not stall this stream —
                // and answer with the same id. No executor wired (tests/minimal hosts) answers
                // an error so the peer falls back to heuristics instead of waiting its deadline.
                let executor = intelligenceExecutor
                Task {
                    let result = await executor?(request)
                        ?? WireIntelligenceResult(id: request.id, error: "no local model available")
                    await client.send(.intelligenceResult(result))
                }
            case .relayMembership(let membership):
                // The peer issued us admission to its relay room — persist it so a later reconnect
                // can dial that stable room when the peer's LAN port has gone stale (mesh healing).
                await persistRelayMembership(membership, for: deviceID)
            case .runnerPoolCredential(let credential):
                // The peer shared the owner's runner-pool credential (HYDRANGEA_RUNNER item 4) —
                // merge it (newest updatedAt wins) so this Mac manages the same pool.
                await mergePoolCredential?(credential)
            case .chatStarted(let outcome):
                // A dispatch ack (mesh dispatch) — up to the app's requestID correlation map.
                await chatStartedHandler?(outcome, deviceID)
            case .projectCreated(let outcome):
                // A dispatch-time clone outcome — up to the app's requestID correlation map.
                await projectCreatedHandler?(outcome, deviceID)
            case .casts(let batch):
                // Live mesh casts from the peer — ingest (dedup) + re-broadcast fresh rows.
                await castHandler?(.live(batch.casts), deviceID)
            case .castCatchUp(let catchUp):
                // One catch-up batch for one (origin, channel) — the ingest path applies
                // `reset` (baseline replace) on the first batch and appends the rest.
                await castHandler?(.catchUp(catchUp), deviceID)
            case .peerList(let peers):
                // Only targets that newly became reachable through this peer count as a change:
                // every bridge attempt re-requests peer lists, so poking on any list would loop.
                func bridgeable(_ list: [PeerSummary]) -> Set<String> {
                    Set(list.filter { $0.online && $0.bridgeTransport != nil }.map(\.deviceID))
                }
                let before = bridgeable(presence[deviceID]?.remotePeers ?? [])
                setPresence(deviceID) { $0.remotePeers = peers }
                noteBridgeCandidateChanged(
                    deviceID, onlyFor: bridgeable(peers).subtracting(before))
            case .meshRoster(let push):
                // The peer Mac gossiped its group view (mesh "join") — route it into the app's
                // single merge path, which pins new mac members, applies revocations, reconciles
                // (so we start dialing newcomers), and re-gossips onward.
                var relayRevocationCandidates: [String] = []
                // A guest's tombstones are ignored by the merge (roster rule 1), so they must not
                // drive relay revocations either.
                let senderIsGuest = await store.device(deviceID)?.isGuest ?? false
                for tombstone in push.tombstones
                    where tombstone.deviceID != config.deviceID && !senderIsGuest
                {
                    if let live = await store.device(tombstone.deviceID),
                       live.pairedAt > tombstone.revokedAt { continue }
                    relayRevocationCandidates.append(tombstone.deviceID)
                }
                // Apply every local tombstone before any best-effort network revoke can stall.
                await mergeRoster?(push, deviceID)
                for revokedDeviceID in relayRevocationCandidates {
                    guard await store.device(revokedDeviceID) == nil else { continue }
                    await config.revokeRelayMembership?(revokedDeviceID)
                }
            case .sessionList(let list):
                setPresence(deviceID) {
                    $0.sessions = list
                    $0.sessionListReceived = true
                }
            case .sessionUpdated(let summary):
                setPresence(deviceID) { p in
                    if let i = p.sessions.firstIndex(where: { $0.sessionID == summary.sessionID }) {
                        p.sessions[i] = summary
                    } else {
                        p.sessions.append(summary)
                    }
                }
            case .dashboard(let snapshot):
                setPresence(deviceID) {
                    $0.dashboard = snapshot
                    $0.dashboardReceived = true
                }
            // Open remote session (mesh session sync): stream the viewed peer session's transcript +
            // approvals to the app. Only when this peer is the one being viewed and the id matches.
            case .snapshot(let snap):
                openSessionSubs[SessionSubscriptionKey(
                    deviceID: deviceID, sessionID: snap.summary.sessionID)]?.yield(.snapshot(snap))
            case .events(let batch):
                openSessionSubs[SessionSubscriptionKey(
                    deviceID: deviceID, sessionID: batch.sessionID)]?.yield(.events(batch.events))
            case .approvalRequested(let req):
                let tree = WorkerSessionTree(presence[deviceID]?.sessions ?? [])
                for (key, continuation) in openSessionSubs where key.deviceID == deviceID {
                    if tree.contains(req.sessionID, inSubtreeOf: key.sessionID) {
                        continuation.yield(.approvalRequested(req))
                    }
                }
            case .approvalResolved(let res):
                for (key, continuation) in openSessionSubs where key.deviceID == deviceID {
                    continuation.yield(.approvalResolved(res))
                }
            case .toolSummaries(let batch):
                openSessionSubs[SessionSubscriptionKey(
                    deviceID: deviceID, sessionID: batch.sessionID)]?
                    .yield(.toolSummaries(batch.summaries))
            case .transcriptReverted(let r):
                // The owner reverted/undid this session. Shrink the on-screen view if it's the one
                // open here, and truncate any mirror we hold so a later open (which seeds from the
                // mirror) doesn't resurrect the dropped tail.
                openSessionSubs[SessionSubscriptionKey(deviceID: deviceID, sessionID: r.sessionID)]?
                    .yield(.reverted(throughSeq: r.throughSeq))
                await revertHandler?(r.sessionID, r.throughSeq, r.revertEpoch, deviceID)
            // Session transfer replies (mesh P5) — route to the active transfer channel for this
            // peer, if one is open. Dropped otherwise (no transfer in flight).
            case .transferAccept(let a): transferSinks[deviceID]?.yield(.accept(a))
            case .transferReject(let r): transferSinks[deviceID]?.yield(.reject(r))
            case .transferReady(let id): transferSinks[deviceID]?.yield(.ready(id))
            case .transferCommitted(let id): transferSinks[deviceID]?.yield(.committed(id))
            case .transferChunkAck(let ack): transferSinks[deviceID]?.yield(.chunkAck(ack))
            // Full-transcript fetch replies (mesh sync) — route by requestID to the matching
            // sink. `complete`/`unavailable` are terminal, so finish the sink after yielding.
            case .transcriptChunk(let chunk):
                fetchSinks[chunk.requestID]?.continuation.yield(.chunk(chunk))
            case .transcriptFetchComplete(let done):
                fetchSinks[done.requestID]?.continuation.yield(.complete(done))
                finishFetch(done.requestID)
            case .transcriptUnavailable(let un):
                fetchSinks[un.requestID]?.continuation.yield(.unavailable(un))
                finishFetch(un.requestID)
            case .hydrangeaHeads(let reply):
                receiveHydrangeaHeadsPage(reply)
            case .hydrangeaHeadAdvanced(let head):
                noteHeadPushedDuringFetches(head, from: deviceID)
                if let observer = hydrangeaHeadObserver {
                    // A bounded head goes on once complete (`completingPushedRetention`).
                    if HydrangeaRetentionRoots.isPartial(head) {
                        completingPushedRetention(head, from: deviceID)
                    } else {
                        Task { await observer(head, deviceID) }
                    }
                }
            case .hydrangeaStorageChanged(let storage):
                setPresence(deviceID) { $0.hydrangeaStorage = storage }
                await recordStorageObservation(storage, from: deviceID)
            case .hydrangeaLockLedgerAdvanced(let head):
                // Lock-ledger push (HYDRANGEA_SHARDING §17.5): a `lock`-stream head is chain-
                // synced exactly like any other Hydrangea head; the observer's sync completion
                // also re-folds lock state and re-checks release fences.
                if let observer = hydrangeaHeadObserver {
                    Task { await observer(head, deviceID) }
                }
            case .hydrangeaLockDecision(let decision):
                settleHydrangeaLockDecision(decision)
            case .hydrangeaLockTryDecision(let decision):
                settleHydrangeaLockTryDecision(decision, from: deviceID)
            case .hydrangeaManifestData(let data):
                settleHydrangeaBlob(requestID: data.requestID, id: data.id, blob: data.blob, on: nil)
            case .hydrangeaManifestUnavailable(let un):
                if un.id != nil || !refuseHydrangeaHeadFetch(un.requestID) {
                    settleHydrangeaBlob(requestID: un.requestID, id: un.id, blob: nil, on: nil)
                }
            case .hydrangeaShardData(let data):
                settleHydrangeaBlob(
                    requestID: data.requestID, id: data.id, blob: data.blob,
                    on: liveClients[deviceID])
            case .hydrangeaShardUnavailable(let un):
                settleHydrangeaBlob(requestID: un.requestID, id: un.id, blob: nil, on: nil)
            case .appEvent(let namespace, let body):
                // Symmetric with the host's inbound gate: an app message is only routed over a
                // connection that negotiated the bit. Without this a host could push app payloads
                // into the app's inbox on a link where routing was never agreed.
                if peerCapabilities[deviceID]?.canRouteAppMessages == true,
                   SyncAppMessage.isValidNamespace(namespace)
                {
                    await appMessageHandler?(namespace, body, deviceID)
                }
            case .directAnswer(let hostOffer):
                directBox?.deliver(.answer(hostOffer))
            case .directGo:
                directBox?.deliver(.go)
            case .directDecline(let reason):
                directBox?.deliver(.decline(reason))
            case .sessionDiff(let diff):
                // T4: the host's answer to `fetchDiff`, matched by (device, session); nobody
                // waiting drops it, as before.
                settleDiff(
                    SessionSubscriptionKey(deviceID: deviceID, sessionID: diff.sessionID), .diff(diff))
            case .wireError(let wire):
                // T4: a diff refusal carries no request id, so it settles a waiting diff only when
                // it has the diff's code, a session this device waits on, and the diff's message
                // (`ConnectionHandler.noDiffMessage`): a refused `.subscribe` is the same code and
                // session with another message and must not settle one.
                if wire.code == .unknownSession, wire.message == ConnectionHandler.noDiffMessage,
                   let refusedSession = wire.sessionID {
                    settleDiff(
                        SessionSubscriptionKey(deviceID: deviceID, sessionID: refusedSession),
                        .refused(wire))
                }
                // Pre-session failures ("handshake closed" from a one-sided revoke or a host
                // mid-restart) arrive here too, not just as `.failed` — gate them the same way
                // so a redialing-but-offline peer reads as a quiet gray dot, not a cryptic
                // orange error. Only a fault on a *live* session is worth surfacing.
                if becameReady {
                    setPresence(deviceID) { $0.lastError = wire.message }
                }
            case .failed(let reason):
                // Routine dial fallback shouldn't read as an error; only surface post-ready
                // failures (a live session dying mid-flight).
                if becameReady {
                    setPresence(deviceID) { $0.lastError = reason }
                }
            case .closed:
                break
            default:
                break
            }
        }
        deadline.cancel()
        // The upgrade driver (if any) dies with the connection — its mux is closed below.
        directTask?.cancel()
        optimizationTask?.cancel()
        heartbeatSampler?.stop()
        directBox?.finish()
        // Streams opened through this peer end with the connection; any mux they were attached
        // to fails back to its relay leg.
        await bridgeTable?.connectionEnded()
        bridgeBox?.finish()
        if let bridgeTable, bridgeTables[deviceID] === bridgeTable {
            bridgeTables[deviceID] = nil
            bridgeOfferBoxes[deviceID] = nil
        }
        if let directTrigger, directTriggers[deviceID] === directTrigger {
            directTriggers[deviceID] = nil
        }
        // The event stream ends on disconnect *or* on our own task's cancellation — make
        // sure the channel is really down in the second case.
        await client.disconnect()
        if liveClients[deviceID] === client {
            liveClients[deviceID] = nil
            sessionMuxes[deviceID] = nil
        }
        // A transfer in flight over this connection can't survive its drop (mesh P5) — tell the
        // coordinator so it fails cleanly instead of hanging on the next reply.
        transferSinks[deviceID]?.yield(.disconnected("connection to the other Mac dropped"))
        // Any in-flight transcript fetches over this connection (mesh sync) die with it — fail
        // them so the coordinator moves on to the next holder instead of hanging.
        for (requestID, sink) in fetchSinks where sink.deviceID == deviceID {
            sink.continuation.yield(.disconnected)
            sink.continuation.finish()
            fetchSinks[requestID] = nil
        }
        // In-flight Hydrangea fetches likewise settle now (with whatever landed) so the sync
        // coordinator falls through to the next holder instead of hanging on a dead wire.
        // Partial pages die with the wire.
        for (requestID, sink) in hydrangeaHeadSinks where sink.deviceID == deviceID {
            settleHydrangeaHeadFetch(requestID, returning: nil)
        }
        for (requestID, collector) in hydrangeaBlobSinks where collector.deviceID == deviceID {
            hydrangeaBlobSinks[requestID] = nil
            collector.continuation.resume(returning: collector.blobs)
        }
        // Parked remote lock acquires die with the wire — resume nil so the proxy retries
        // against the authority once reconnected (never granted locally; §17.3 fail-closed).
        for (requestID, sink) in hydrangeaLockSinks where sink.deviceID == deviceID {
            hydrangeaLockSinks[requestID] = nil
            sink.continuation.resume(returning: nil)
        }
        // A batched request dies with the wire the same way: nil, never a grant.
        for (requestID, sink) in hydrangeaLockTrySinks where sink.deviceID == deviceID {
            hydrangeaLockTrySinks[requestID] = nil
            sink.timeout.cancel()
            sink.continuation.resume(returning: nil)
        }
        // An open remote session on this peer likewise dies with the connection.
        for (key, continuation) in openSessionSubs where key.deviceID == deviceID {
            continuation.yield(.disconnected)
            continuation.finish()
            openSessionSubs[key] = nil
        }
        // T4: a diff waiting on this connection dies with it.
        settleDiffs(on: deviceID, .notConnected)
        return becameReady
    }

    /// Complete the relay→LAN optimization only if this is still the current live client. The
    /// manage loop immediately reconnects on the proven endpoint; Relay remains its first fallback.
    private func promoteRelaySessionToLAN(
        deviceID: String, endpoint: PeerEndpoint, client: SyncClient
    ) async {
        guard liveClients[deviceID] === client, presence[deviceID]?.transport == .relay else { return }
        promotedLANEndpoints[deviceID] = endpoint
        await client.disconnect()
    }

    /// The live data path of a peer session changed (direct upgrade / failback) — reflect it
    /// in presence so the UI reads "Connected · Direct" while frames bypass the relay.
    private func noteDirectPathChanged(deviceID: String, hint: SyncTransportHint) {
        setPresence(deviceID) {
            guard $0.connected else { return }
            $0.transport = hint
        }
    }

    // MARK: - Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3)

    /// Whether this client reaches `deviceID` over a live non-relay session that is not itself a
    /// bridged leg: the only sessions a bridge may carry, as the onward leg or as the client's
    /// first leg. Never more than one bridge.
    private func hasUnbridgedDirectSession(to deviceID: String) -> Bool {
        guard let presence = presence[deviceID], presence.connected,
              let transport = presence.transport, transport != .relay
        else { return false }
        return sessionMuxes[deviceID]?.directLegBridgeDeviceID == nil
    }

    /// `deviceID` may now bridge for other relay sessions: it came up without the relay (all of
    /// them, `onlyFor` nil), or its peer list newly shows these targets reachable (`onlyFor`).
    /// Cuts those sessions' driver backoff short.
    private func noteBridgeCandidateChanged(_ deviceID: String, onlyFor targets: Set<String>? = nil) {
        guard config.bridgeEnabled, bridgeTables[deviceID] != nil,
              hasUnbridgedDirectSession(to: deviceID)
        else { return }
        for (other, trigger) in directTriggers where other != deviceID {
            if let targets, !targets.contains(other) { continue }
            trigger.poke()
        }
    }

    /// One bridge attempt for the relay session to `target` (the driver's fallback after a
    /// failed punch). Picks a Mac this client reaches without the relay that advertises
    /// `canBridge`, preferring one whose own peer list says it reaches `target` without the
    /// relay, and LAN over Tailnet over a punched path. Nil when there is nobody to try.
    func bridgeAttempt(
        to target: String, mux: MultipathFrameChannel, attempt: Int
    ) async -> DirectAttemptOutcome? {
        guard config.bridgeEnabled, mux.canAttachDirect,
              let targetClient = liveClients[target], let replies = bridgeOfferBoxes[target]
        else { return nil }
        func reachesTarget(_ p: PeerPresence) -> Bool {
            p.remotePeers.contains { $0.deviceID == target && $0.online && $0.bridgeTransport != nil }
        }
        func rank(_ t: SyncTransportHint?) -> Int {
            switch t { case .lan: 0; case .tailnet: 1; case .direct: 2; default: 3 }
        }
        let candidates = presence.values
            .filter { $0.deviceID != target && bridgeTables[$0.deviceID] != nil
                && hasUnbridgedDirectSession(to: $0.deviceID) }
            .sorted {
                let (a, b) = (reachesTarget($0), reachesTarget($1))
                if a != b { return a }
                return rank($0.transport) < rank($1.transport)
            }
        // Peer lists are pulled; ask for fresh ones so the next attempt ranks on current links.
        for candidate in candidates.prefix(3) {
            await liveClients[candidate.deviceID]?.send(.listPeers)
        }
        guard let bridge = candidates.first, let table = bridgeTables[bridge.deviceID] else {
            return nil
        }
        return await BridgeUpgrade.attempt(
            number: attempt, mux: mux, targetDeviceID: target, bridge: table,
            offerReplies: replies,
            sendToTarget: { [weak targetClient] msg in await targetClient?.send(msg) })
    }

    /// One direct-upgrade attempt on a relay session ended: log it (category `mesh-direct`) and
    /// keep it on presence so the Mesh Viewer can say why the peer is still on the relay.
    private func noteDirectOutcome(deviceID: String, _ outcome: DirectAttemptOutcome) {
        let device = String(deviceID.prefix(8))
        meshDirectLog.notice("direct attempt peer=\(device, privacy: .public) \(outcome.logFields, privacy: .public)")
        setPresence(deviceID) {
            guard $0.connected else { return }
            $0.directOutcome = outcome
        }
    }

    /// Persist a relay membership a peer pushed (`HostMsg.relayMembership`) so a later reconnect can
    /// dial its stable relay room. Idempotent — skips the store write when the token is unchanged.
    private func persistRelayMembership(_ membership: WireRelayMembership, for deviceID: String) async {
        guard var record = await store.device(deviceID) else { return }
        guard record.relayMembershipToken != membership.token || record.relayURL != membership.url
        else { return }
        record.relayMembershipToken = membership.token
        record.relayURL = membership.url
        await store.upsert(record)
    }

    /// Refresh the stored record from a live welcome: newest name + addresses win.
    /// The fleet-gate observation carried by a host's `Welcome` (SDK design §7.1.1, §7.4 steps
    /// 2/5) — the outbound mirror of what `ConnectionHandler` records for an inbound `Hello`.
    /// Both sides fold it in through `PeerWireObservation.merge`, so the sticky/regression rules
    /// live in exactly one place and two Macs cannot compute different answers.
    static func observation(from welcome: Welcome, at now: Date) -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: welcome.capabilities.canOpenSealedV2 ? now : nil,
            lastAdvertisedCanOpenSealedV2: welcome.capabilities.canOpenSealedV2,
            canRestoreHydrangeaRetainedRootsV1At:
                welcome.capabilities.canRestoreHydrangeaRetainedRootsV1 ? now : nil,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1:
                welcome.capabilities.canRestoreHydrangeaRetainedRootsV1,
            maxDecodableWireDialect: welcome.capabilities.maxDecodableWireDialect,
            negotiatedWireDialect: welcome.protocolVersion,
            channel: welcome.channel,
            hydrangeaStorage: welcome.capabilities.hydrangeaStorage,
            observedAt: now,
            // Live, not sticky: `MeshRosterMerge` reads it as the sender's bit (rule 7).
            lastAdvertisedCanHoldGuests: welcome.capabilities.canHoldGuests,
            lastAdvertisedCanHoldVaultEntries: welcome.capabilities.canHoldVaultEntries,
            lastAdvertisedCanHostVaultExecutors: welcome.capabilities.canHostVaultExecutors)
    }

    private func recordStorageObservation(
        _ storage: WireHydrangeaStoragePresence, from deviceID: String
    ) async {
        guard var record = await store.device(deviceID) else { return }
        let now = Date()
        // Storage-only fold: a push is not a handshake, so it must not pass through `merge`, which
        // would reset the sticky crypto/restore advertisements to `false` and read as regressed.
        // Storage-only fold: a push is not a handshake, so it must not pass through `merge`, which
        // would reset the sticky crypto/restore advertisements to `false` and read as regressed.
        var observation = record.wireObservation ?? PeerWireObservation()
        observation.mergeStorage(storage, observedAt: now)
        record.wireObservation = observation
        await store.upsert(record)
    }

    private func refreshRecord(deviceID: String, welcome: Welcome) async -> Bool {
        guard var record = await store.device(deviceID) else { return false }
        if let signingKey = welcome.host.signingPublicKey {
            guard signingKey.count == 32,
                  record.signingPublicKey == nil || record.signingPublicKey == signingKey
            else { return false }
            record.signingPublicKey = record.signingPublicKey ?? signingKey
        }
        record.label = welcome.host.hostName
        let now = Date()
        record.lastSeenAt = now
        record.wireObservation = (record.wireObservation ?? PeerWireObservation())
            .merging(Self.observation(from: welcome, at: now))
        if let fresh = welcome.addresses, !fresh.isEmpty {
            // Merge per-field, don't replace: a welcome sent while the peer's tailnet node is still
            // coming up carries a LAN-only snapshot, and a blob-replace would wipe the tailnet IP we
            // need to reach it once we're off its LAN. See `PeerAddresses.merged(with:)`.
            record.addresses = record.addresses?.merged(with: fresh) ?? fresh
        }
        await store.upsert(record)
        return true
    }

    // MARK: - Presence plumbing

    private func setPresence(_ deviceID: String, _ mutate: (inout PeerPresence) -> Void) {
        // Never resurrect a peer whose dial loop is gone. After unpair/revoke, `reconcile`
        // cancels the manage task and drops `loops[deviceID]` + `presence[deviceID]` — but a
        // `.ready`/`.wireError` event the cancelled task's `for await` already dequeued still
        // runs and would re-create a permanent "connected" zombie via the `?? PeerPresence(…)`
        // fallback. The loop's presence is authoritative only while its entry exists.
        guard loops[deviceID] != nil else { return }
        var entry = presence[deviceID] ?? PeerPresence(deviceID: deviceID, label: deviceID)
        let wasConnected = entry.connected
        mutate(&entry)
        if wasConnected, !entry.connected {
            hydrangeaDisconnectedAt[deviceID] = hydrangeaHeadsClock.now()
        }
        presence[deviceID] = entry
        publish()
    }

    private func sortedPresence() -> [PeerPresence] {
        presence.values.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private func publish() {
        emit?.yield(sortedPresence())
    }

    // MARK: - Endpoint derivation

    /// Dial candidates from a stored peer record: LAN first (cheap, same network), then
    /// tailnet (fixed sync port — the IP alone is enough).
    static func endpoints(for addresses: PeerAddresses?) -> [PeerEndpoint] {
        guard let addresses else { return [] }
        var result: [PeerEndpoint] = []
        result.append(contentsOf: (addresses.lanCandidates ?? []).map {
            .lan(host: $0.host, port: $0.port)
        })
        if let lan = addresses.lanHint, let endpoint = parseHostPort(lan) {
            result.append(.lan(host: endpoint.host, port: endpoint.port))
        }
        if let tailnet = addresses.tailnet, !tailnet.isEmpty {
            result.append(.tailnet(host: tailnet, port: SyncTransportSetting.tailnetPort))
        }
        return result
    }

    /// Derive candidates from a pairing payload's explicit hints (ports included). The shared
    /// planner applies the same LAN → Tailnet → Relay policy used by managed reconnects.
    static func endpoints(fromPayload payload: PairingPayload) -> [PeerEndpoint] {
        var result: [PeerEndpoint] = []
        result.append(contentsOf: (payload.lanCandidates ?? []).map {
            .lan(host: $0.host, port: $0.port)
        })
        if let host = payload.lanHost, let port = payload.lanPort {
            result.append(.lan(host: host, port: port))
        }
        if let host = payload.tailnetHost, let port = payload.tailnetPort {
            result.append(.tailnet(host: host, port: port))
        }
        if let token = payload.relayMembershipToken, !token.isEmpty {
            result.append(.relay(baseURLString: payload.relayURL, membershipToken: token))
        }
        return result
    }

    /// Race a transport open against the planner's per-candidate connect bound. Production
    /// dialers honor task cancellation; the losing task is cancelled before this scope returns.
    private func dialWithDeadline(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let dialer = self.dialer
        let timeout = candidatePlanner.deadlines.connect
        return try await withThrowingTaskGroup(of: (any FrameChannel).self) { group in
            group.addTask { try await dialer.dial(endpoint) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw PeerDialError.timedOut
            }
            guard let channel = try await group.next() else { throw PeerDialError.timedOut }
            group.cancelAll()
            return channel
        }
    }

    /// Only errors sealed by an authenticated host decision (or the authenticated channel gate)
    /// terminate pairing. Everything else is an endpoint-local connection/authentication failure.
    private static func terminalPairingError(for error: WireError) -> PeerPairError? {
        guard error.message == MeshPairing.declinedMessage || error.code == .channelMismatch
        else { return nil }
        return .declined(error.message)
    }

    /// Busy is authenticated but candidate-local: another path may be the suspended original
    /// request. If every candidate reports/falls through, surface an honest retry-later result.
    private static func retryablePairingError(for error: WireError) -> PeerPairError? {
        guard error.code == .pairingBusy else { return nil }
        return .hostStillDeciding
    }

    /// Preserve every payload bootstrap field before a Welcome overlays its present fields.
    static func addresses(fromPayload payload: PairingPayload) -> PeerAddresses {
        var lanHint: String?
        if let host = payload.lanHost, let port = payload.lanPort {
            lanHint = "\(host):\(port)"
        }
        return PeerAddresses(
            lanHint: lanHint, lanCandidates: payload.lanCandidates, tailnet: payload.tailnetHost,
            relayRoomID: payload.relayRoomID, updatedAt: Date())
    }

    /// "host:port" → parts. Splits on the *last* colon so a bracketed IPv6 host survives.
    static func parseHostPort(_ hint: String) -> (host: String, port: UInt16)? {
        guard let colon = hint.lastIndex(of: ":"),
              let port = UInt16(hint[hint.index(after: colon)...])
        else { return nil }
        var host = String(hint[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { return nil }
        return (host, port)
    }
}

// MARK: - Session diff result (tenancy T4)

/// The outcome of `PeerClient.fetchDiff`. Also reachable as `PeerClient.PeerDiffResult`.
package enum PeerDiffResult: Sendable, Equatable {
    case diff(WireSessionDiff)
    /// The host's `WireError` (a guest refused gets `.unknownSession`, existence not disclosed).
    case refused(WireError)
    case notConnected
    case timedOut
}

extension PeerClient {
    package typealias PeerDiffResult = HydrangeaMesh.PeerDiffResult
}

// MARK: - Dial failures

/// `PeerClient`'s dial diagnostics: `notice` lines from the redial loop, one category so an
/// unreachable peer reads from one place.
let peerDialLogger = Logger(subsystem: "com.nucleic", category: "mesh-dial")

/// The bridge's onward leg (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.3 step 3): this node's own
/// session to the target, when it rides LAN, Tailnet or a punched path (never the relay, never a
/// bridge) and the target advertises `canBridge`.
extension PeerClient: BridgeUplink {
    public func openBridgeStream(
        to targetDeviceID: String, token: Data, originDeviceID: String
    ) async -> BridgedFrameChannel? {
        guard config.bridgeEnabled, hasUnbridgedDirectSession(to: targetDeviceID),
              let table = bridgeTables[targetDeviceID]
        else { return nil }
        return await table.open(
            targetDeviceID: targetDeviceID, token: token, originDeviceID: originDeviceID)
    }
}

/// Why a paired peer cannot be reached right now: the last failed redial, kept on its presence.
///
/// Equality is the failure's identity — what is failing, where, and since when — and leaves out
/// `attempts` and `lastAttemptAt`, which advance on every retry. A retry loop republishing the same
/// failure every 1.5 s must not read as a change to anything that compares presences (the
/// sidebar's row would redraw on every attempt). Read the counters as plain fields.
public struct PeerDialFailure: Sendable, Codable, Equatable {
    public enum Reason: String, Sendable, Codable {
        /// The host answered and refused the connection (ECONNREFUSED): up, but not listening.
        case refused
        case timedOut
        /// No address is known for the peer, so there was nothing to dial.
        case noAddress
        /// No route to the host or network (EHOSTUNREACH, ENETUNREACH, host or network down).
        case unreachable
        /// The connection opened but no session came of it.
        case sessionFailed
        case other

        /// The short phrase the log and the sidebar's unreachable row use.
        public var phrase: String {
            switch self {
            case .refused: "connection refused"
            case .timedOut: "timed out"
            case .noAddress: "no address"
            case .unreachable: "host unreachable"
            case .sessionFailed: "connected, but no session started"
            case .other: "connection failed"
            }
        }
    }

    public let reason: Reason
    /// The endpoint that failed, as ``PeerEndpoint/dialDescription`` spells it; nil when there was
    /// nothing to dial. Never carries a token or other secret.
    public let endpoint: String?
    /// The POSIX errno, when the failure carried one.
    public let errnoCode: Int32?
    public let errorDomain: String?
    public let errorCode: Int?
    /// Failed attempts in this unbroken run, one per endpoint tried.
    public let attempts: Int
    /// When this run of failures began; the run ends when a session is established.
    public let firstFailureAt: Date
    public let lastAttemptAt: Date

    public init(
        reason: Reason, endpoint: String? = nil, errnoCode: Int32? = nil,
        errorDomain: String? = nil, errorCode: Int? = nil, attempts: Int = 1,
        firstFailureAt: Date, lastAttemptAt: Date? = nil
    ) {
        self.reason = reason
        self.endpoint = endpoint
        self.errnoCode = errnoCode
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.attempts = attempts
        self.firstFailureAt = firstFailureAt
        self.lastAttemptAt = lastAttemptAt ?? firstFailureAt
    }

    public static func == (lhs: PeerDialFailure, rhs: PeerDialFailure) -> Bool {
        lhs.reason == rhs.reason && lhs.endpoint == rhs.endpoint
            && lhs.errnoCode == rhs.errnoCode && lhs.errorDomain == rhs.errorDomain
            && lhs.errorCode == rhs.errorCode && lhs.firstFailureAt == rhs.firstFailureAt
    }

    /// The first eight characters of a device ID: enough to tell peers apart in a log.
    static func shortID(_ deviceID: String) -> String { String(deviceID.prefix(8)) }

    func logLine(peer deviceID: String, suppressed: Int) -> String {
        var line = "peer \(Self.shortID(deviceID)) dial failed"
        if let endpoint { line += " via \(endpoint)" }
        line += ": \(reason.phrase)"
        if let errnoCode { line += " (errno \(errnoCode))" }
        line += " [attempt \(attempts)]"
        if suppressed > 0 { line += " (\(suppressed) earlier failures not logged)" }
        return line
    }

    /// What a thrown dial error says: a reason, and whichever of errno, domain and code it carries.
    /// The production dialers wrap a transport error's text in `PeerDialError.unreachable`, so the
    /// errno is recovered from the text when the error itself isn't a POSIX one.
    static func classify(_ error: any Error) -> (
        reason: Reason, errnoCode: Int32?, errorDomain: String?, errorCode: Int?
    ) {
        let ns = error as NSError
        var errnoCode: Int32?
        var text = "\(error)"
        if ns.domain == NSPOSIXErrorDomain { errnoCode = Int32(truncatingIfNeeded: ns.code) }
        if let dial = error as? PeerDialError {
            switch dial {
            case .timedOut:
                return (.timedOut, nil, ns.domain, ns.code)
            case .unreachable(let detail):
                text = detail
            }
        }
        let lowered = text.lowercased()
        if errnoCode == nil { errnoCode = embeddedErrno(in: lowered) }
        let reason: Reason
        if let errnoCode, let byErrno = Self.reason(forErrno: errnoCode) {
            reason = byErrno
        } else if lowered.contains("refused") {
            reason = .refused
        } else if lowered.contains("timed out") || lowered.contains("timeout")
            || lowered.contains("timedout")
        {
            reason = .timedOut
        } else if lowered.contains("unreachable") || lowered.contains("no route")
            || lowered.contains("host is down") || lowered.contains("network is down")
        {
            reason = .unreachable
        } else {
            reason = .other
        }
        return (reason, errnoCode, ns.domain, ns.code)
    }

    private static func reason(forErrno code: Int32) -> Reason? {
        switch code {
        case ECONNREFUSED: .refused
        case ETIMEDOUT: .timedOut
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN: .unreachable
        default: nil
        }
    }

    /// The errno in a transport error's description — `POSIXErrorCode(rawValue: 61)`,
    /// `errnoCode: 111` — if it names one.
    private static func embeddedErrno(in lowered: String) -> Int32? {
        for marker in ["rawvalue: ", "errnocode: ", "errno: ", "errno "] {
            guard let range = lowered.range(of: marker) else { continue }
            let digits = lowered[range.upperBound...].prefix { $0.isNumber }
            if let value = Int32(digits) { return value }
        }
        return nil
    }
}

extension PeerEndpoint {
    /// The endpoint as a log line or the sidebar can show it: where it points, never the relay
    /// membership token or anything else that authenticates.
    public var dialDescription: String {
        switch self {
        case .lan(let host, let port): "lan \(host):\(port)"
        case .tailnet(let host, let port): "tailnet \(host):\(port)"
        case .bonjour(let serviceName, _): "bonjour \(serviceName)"
        case .relay: "relay"
        }
    }
}

/// The dial-failure log's rate limit: at most 5 lines per 60 s for one peer, then silence, with the
/// count of what was skipped reported on the next line that is let through.
struct PeerDialLogLimiter: Sendable {
    static let maxLines = 5
    static let window: Duration = .seconds(60)

    private var windowStart: ContinuousClock.Instant?
    private var emitted = 0
    /// Failures skipped since the last line that was logged.
    private(set) var suppressed = 0

    /// Whether a failure at `now` may be logged. Non-nil admits it, carrying the number of earlier
    /// failures that went unlogged (and clears it); nil means skip this one.
    mutating func admit(at now: ContinuousClock.Instant) -> Int? {
        if let start = windowStart, now - start >= Self.window {
            windowStart = nil
            emitted = 0
        }
        guard emitted < Self.maxLines else {
            suppressed += 1
            return nil
        }
        if windowStart == nil { windowStart = now }
        emitted += 1
        defer { suppressed = 0 }
        return suppressed
    }
}

/// A `TransferChannel` bound to the live `SyncClient` `PeerClient` holds for one destination Mac
/// (mesh P5): sends transfer verbs over that client and surfaces its replies. The source
/// coordinator drives it; `PeerClient.closeTransferChannel` ends it.
public struct PeerClientTransferChannel: TransferChannel {
    private let peerClient: PeerClient
    private let deviceID: String
    private let stream: AsyncStream<TransferReply>

    init(peerClient: PeerClient, deviceID: String, stream: AsyncStream<TransferReply>) {
        self.peerClient = peerClient
        self.deviceID = deviceID
        self.stream = stream
    }

    public func send(_ msg: ClientMsg) async { await peerClient.sendTransfer(msg, to: deviceID) }
    public func replies() -> AsyncStream<TransferReply> { stream }
}

// MARK: - Paged heads

/// The pages of one paged `hydrangeaHeads` reply, folded in order. The caller sees the union only
/// once the last page lands; until then nothing of it is applied anywhere, so a fetch that ends
/// early (a drop, a refusal, a stall) leaves the requester's view exactly as it was.
struct HydrangeaHeadsAssembly {
    enum Outcome: Equatable {
        /// More pages are due.
        case incomplete
        /// The whole snapshot, as one unpaged reply.
        case complete(HydrangeaHeadsReply)
        /// A page out of order or disagreeing on the count: the snapshot cannot be trusted.
        case invalid
        /// More pages, or more bytes, than any honest snapshot needs (`maxPages`, `maxBytes`):
        /// nothing more of it is held.
        case overBound
    }

    /// `reply` with `pushes` (heads the peer pushed while the fetch was in flight, in arrival
    /// order) folded in monotonically by (ownerGeneration, snapshotSeq): a pushed head newer than
    /// the snapshot's for its key replaces it, one for a key the snapshot lacks is added only when
    /// the snapshot carries heads for that key's project (otherwise the push may predate the host
    /// evicting the project, and the full report's omission is the newer truth), an older one
    /// changes nothing, and one at the snapshot's position with another manifest rides along
    /// beside it, so the coordinator still sees that conflict.
    static func folding(
        _ pushes: [HydrangeaHead], into reply: HydrangeaHeadsReply
    ) -> HydrangeaHeadsReply {
        guard !pushes.isEmpty else { return reply }
        func position(_ head: HydrangeaHead) -> (UInt64, UInt64) {
            (head.ownerGeneration, head.snapshotSeq)
        }
        let snapshotProjects = Set(reply.heads.map(\.key.projectUUID))
        var heads = reply.heads
        var indices: [HydrangeaStoredHeadKey: [Int]] = [:]
        for (index, head) in heads.enumerated() {
            indices[HydrangeaStoredHeadKey(head: head), default: []].append(index)
        }
        var replaced = Set<Int>()
        for push in pushes {
            let key = HydrangeaStoredHeadKey(head: push)
            let current = (indices[key] ?? []).filter { !replaced.contains($0) }
            guard let newest = current.map({ position(heads[$0]) }).max(by: { $0 < $1 }) else {
                guard snapshotProjects.contains(push.key.projectUUID) else { continue }
                indices[key] = [heads.count]
                heads.append(push)
                continue
            }
            if position(push) > newest {
                replaced.formUnion(current)
                indices[key] = [heads.count]
                heads.append(push)
            } else if position(push) == newest,
                !current.contains(where: { heads[$0].manifestID == push.manifestID })
            {
                indices[key, default: []].append(heads.count)
                heads.append(push)
            }
        }
        return HydrangeaHeadsReply(
            requestID: reply.requestID,
            heads: heads.enumerated().filter { !replaced.contains($0.offset) }.map(\.element),
            appliedProjectPins: reply.appliedProjectPins)
    }

    /// 64 pages of under 1 MiB each: about four times build 1025's 17.56 MB snapshot. A host
    /// stops at the same bound (`ConnectionHandler.exceedsHydrangeaHeadsBound`), with sizes
    /// measured by the encoder of the connection's wire dialect on both sides.
    static let maxPages = 64
    static let maxBytes = 64 * 1024 * 1024

    private var heads: [HydrangeaHead] = []
    private var appliedProjectPins: [HydrangeaAppliedProjectPin] = []
    private var unchangedProjects: [UUID] = []
    private var pageCount: Int?
    private(set) var pagesReceived = 0
    private(set) var bytesReceived = 0

    /// `size` is the page's encoded size; nil measures it with the encoder of `wireDialect`, the
    /// connection's (paged replies only: an unpaged reply is one frame, already under the frame
    /// cap).
    mutating func add(
        _ page: HydrangeaHeadsReply, size: Int? = nil, wireDialect: HydrangeaWireDialect = .v1
    ) -> Outcome {
        guard page.pageIndex == pagesReceived, pageCount == nil || pageCount == page.pageCount
        else { return .invalid }
        guard page.pageCount <= Self.maxPages else { return .overBound }
        if page.pageCount > 1 {
            bytesReceived += size
                ?? ((try? CBOREncoder(wireDialect: wireDialect).encode(page).count) ?? Self.maxBytes)
            guard bytesReceived <= Self.maxBytes else { return .overBound }
        }
        pageCount = page.pageCount
        pagesReceived += 1
        heads += page.heads
        appliedProjectPins += page.appliedProjectPins
        unchangedProjects += page.unchangedProjects
        guard page.isLastPage else { return .incomplete }
        return .complete(HydrangeaHeadsReply(
            requestID: page.requestID, heads: heads, appliedProjectPins: appliedProjectPins,
            unchangedProjects: unchangedProjects))
    }
}

// MARK: - Redial damping

/// The redial loop's backoff counter. A session that ends within `stableSessionThreshold` of its
/// welcome counts as a failure, not a success: a host that closes every connection seconds in
/// (build 1025: a reply over the frame cap reset each link 1-6 s after the welcome) otherwise
/// reset the counter on every cycle and was redialed every 1.5 s forever.
///
/// The delay doubles per consecutive failed cycle from 1.5 s (1.5, 3, 6, 12, 24, then the
/// `Config.maxReconnectDelay` ceiling, 30 s by default) with ±20% jitter, and only a session that
/// lived resets the count (a wake always does; a network path change does unless one took effect
/// in the last `pathResetFloor`). Canary 1032 showed the delay was not what cost an unreachable
/// peer its 70 attempts in 271 s: a "cycle" dialed every candidate in series (13 stale LAN
/// addresses at 4 s each plus the relay) and each endpoint counts as an attempt, while the
/// delay between cycles sat at 1.5 s because the count kept being zeroed. After a failed cycle
/// `budgeted` now bounds a cycle to `cycleEndpointBudget` candidates.
enum PeerRedialDamping {
    static let stableSessionThreshold: Duration = .seconds(30)
    static let delayStep: Double = 1.5
    /// Half-width of the delay's jitter band, as a fraction of the delay.
    static let jitterFraction: Double = 0.2
    /// A path change this soon after a reset that took effect is ignored.
    static let pathResetFloor: Duration = .seconds(30)
    /// The most candidates one redial cycle dials after a failed cycle.
    static let cycleEndpointBudget = 6
    /// From this many consecutive failed cycles the peer is plainly down, not blipping: a cycle
    /// dials only `deepEndpointBudget` candidates (the welcomed endpoint, the relay or tailnet, one
    /// LAN address), which still reaches a returning peer on its next cycle (at most the delay
    /// ceiling away).
    static let deepBackoffFailures = 4
    static let deepEndpointBudget = 3

    static func budget(afterFailedCycles failures: Int) -> Int {
        failures >= deepBackoffFailures ? deepEndpointBudget : cycleEndpointBudget
    }

    /// The counter after one pass of the loop. `sessionLived` is how long the session lasted
    /// after its welcome; nil when the pass produced no session at all.
    static func consecutiveFailures(after previous: Int, sessionLived: Duration?) -> Int {
        guard let sessionLived, sessionLived >= stableSessionThreshold else { return previous + 1 }
        return 0
    }

    /// The wait after `consecutiveFailures` failed cycles. `jitter` is uniform in [0, 1) (0.5 is no
    /// jitter); the ceiling applies after it, so the longest wait is exactly `cap`.
    static func delay(consecutiveFailures: Int, cap: Duration, jitter: Double = 0.5) -> Duration {
        let doublings = min(max(consecutiveFailures, 1) - 1, 16)
        let factor = 1 + (min(max(jitter, 0), 1) * 2 - 1) * jitterFraction
        return min(Duration.seconds(delayStep * Double(1 << doublings) * factor), cap)
    }

    /// The candidates one cycle dials after a failed cycle. Up to `budget`: the endpoint that last
    /// produced a welcome first, then up to half the budget (at least two) of non-LAN candidates
    /// (tailnet, relay, DNS-SD) in their planned order, then a window of the plain LAN addresses
    /// starting at `cursor` (returned advanced), so every stale address is still reached across
    /// cycles. The planned order of what is selected is kept. A list within the budget comes
    /// back whole.
    static func budgeted(
        _ endpoints: [PeerEndpoint], welcomed: PeerEndpoint?, cursor: Int,
        budget: Int = cycleEndpointBudget
    ) -> (endpoints: [PeerEndpoint], cursor: Int) {
        guard endpoints.count > budget else { return (endpoints, cursor) }
        func isPlainLAN(_ endpoint: PeerEndpoint) -> Bool {
            if case .lan = endpoint { return true }
            return false
        }
        let first = welcomed.flatMap { endpoints.contains($0) ? $0 : nil }
        let rest = endpoints.filter { $0 != first }
        let lan = rest.filter(isPlainLAN)
        // Half the budget (at least two) goes to non-LAN candidates, but one slot always stays for
        // the LAN rotation, so a peer whose every remembered address went stale is still reached.
        let fixedLimit = max(0, min(
            max(2, budget / 2), budget - (first == nil ? 0 : 1) - (lan.isEmpty ? 0 : 1)))
        let fixed = Array(rest.filter { !isPlainLAN($0) }.prefix(fixedLimit))
        let slots = budget - (first == nil ? 0 : 1) - fixed.count
        var window: [PeerEndpoint] = []
        var next = cursor
        if !lan.isEmpty, slots > 0 {
            let start = ((cursor % lan.count) + lan.count) % lan.count
            let take = min(slots, lan.count)
            window = (0..<take).map { lan[(start + $0) % lan.count] }
            next = (start + take) % lan.count
        }
        let chosen = rest.filter { fixed.contains($0) || window.contains($0) }
        return ((first.map { [$0] } ?? []) + chosen, next)
    }

    /// Whether this pass ended a session too short to count (the case worth one log line).
    static func isShortSession(_ sessionLived: Duration?) -> Bool {
        sessionLived.map { $0 < stableSessionThreshold } ?? false
    }
}

// MARK: - Retention roots (org.hydrangea.retention.roots)

/// When a roots view last delivered a frame, shared with its idle watchdog.
private final class RetainedRootsViewProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now

    func touch() { lock.withLock { last = .now } }

    func idle(atLeast duration: Duration) -> Bool {
        lock.withLock { last.duration(to: .now) >= duration }
    }
}

extension PeerClient {
    /// `reply` with each bounded head this client can complete from `retainedRootsCache` completed
    /// in place. Any other bounded head stays partial in the reply (the coordinator never adopts
    /// it, and it claims custody only of what its count and digest match) while a page-in runs,
    /// and goes to the head observer once complete. Never waits on the network, so a
    /// deadline-bound fetch (holder confirmation) is as quick as before.
    func completingRetention(
        _ reply: HydrangeaHeadsReply, from deviceID: String
    ) -> HydrangeaHeadsReply {
        guard reply.heads.contains(where: { HydrangeaRetentionRoots.isPartial($0) }) else {
            return reply
        }
        let heads = reply.heads.map { head -> HydrangeaHead in
            guard HydrangeaRetentionRoots.isPartial(head) else { return head }
            noteRetainedRootsPosition(head)
            if let completed = completedFromRetainedRootsCache(head) { return completed }
            startRetainedRootsPageIn(head, from: deviceID, deliverPartialOnFailure: false)
            return head
        }
        return HydrangeaHeadsReply(
            requestID: reply.requestID, heads: heads, appliedProjectPins: reply.appliedProjectPins,
            pageIndex: reply.pageIndex, pageCount: reply.pageCount)
    }

    /// A pushed bounded head reaches the head observer complete: from the cache when it can, else
    /// after a page-in, and as it came (partial, so the coordinator records why it is behind) only
    /// when the page-in failed.
    func completingPushedRetention(_ head: HydrangeaHead, from deviceID: String) {
        noteRetainedRootsPosition(head)
        if let completed = completedFromRetainedRootsCache(head) {
            if let observer = hydrangeaHeadObserver {
                Task { await observer(completed, deviceID) }
            }
            return
        }
        startRetainedRootsPageIn(head, from: deviceID, deliverPartialOnFailure: true)
    }

    /// The lane's last full list plus `head`'s tail, when that reproduces the head's digest.
    func completedFromRetainedRootsCache(_ head: HydrangeaHead) -> HydrangeaHead? {
        let lane = HydrangeaStoredHeadKey(head: head)
        guard let known = retainedRootsCache[lane],
            let completed = HydrangeaRetentionRoots.completed(head, from: known)
        else { return nil }
        rememberRetainedRoots(completed.retention?.retainedRestoreRoots ?? [], lane: lane)
        return completed
    }

    /// Caches `roots` as `lane`'s last full list, most recently used, evicting the least
    /// recently used lanes past `retainedRootsCacheLanes` lanes or `retainedRootsCacheMaxRoots`
    /// roots (the newest list always stays, whatever its size).
    func rememberRetainedRoots(_ roots: [HydrangeaRetainedRestoreRoot], lane: HydrangeaStoredHeadKey) {
        retainedRootsCache[lane] = roots
        retainedRootsCacheOrder.removeAll { $0 == lane }
        retainedRootsCacheOrder.append(lane)
        var total = retainedRootsCache.values.reduce(0) { $0 + $1.count }
        while retainedRootsCacheOrder.count > 1,
            retainedRootsCacheOrder.count > Self.retainedRootsCacheLanes
                || total > Self.retainedRootsCacheMaxRoots
        {
            let evicted = retainedRootsCacheOrder.removeFirst()
            total -= retainedRootsCache.removeValue(forKey: evicted)?.count ?? 0
            retainedRootsNewest[evicted] = nil
        }
    }

    /// Sets one peer's received heads through the pruning observer. Read by tests.
    func setHydrangeaHeadsReceived(_ heads: [HydrangeaHead], for deviceID: String) {
        hydrangeaHeadsReceived[deviceID] = heads
    }

    /// Records `head`'s position as its lane's newest when it is.
    private func noteRetainedRootsPosition(_ head: HydrangeaHead) {
        let lane = HydrangeaStoredHeadKey(head: head)
        let position = (head.ownerGeneration, head.snapshotSeq)
        if let newest = retainedRootsNewest[lane], !(newest < position) { return }
        retainedRootsNewest[lane] = position
    }

    /// `hydrangeaHeadsReceived` without the peers that are no longer paired (gone from
    /// `presence`), or that are disconnected and whose heads last changed more than
    /// `hydrangeaHeadsReceivedRetention` ago; nil when nothing is dropped. Stamps the peers whose
    /// heads changed.
    func prunedHydrangeaHeadsReceived(
        changedFrom old: [String: [HydrangeaHead]]
    ) -> [String: [HydrangeaHead]]? {
        let now = hydrangeaHeadsClock.now()
        for (peer, heads) in hydrangeaHeadsReceived where old[peer] != heads {
            hydrangeaHeadsReceivedAt[peer] = now
        }
        let drop = hydrangeaHeadsReceived.keys.filter { peer in
            guard let present = presence[peer] else { return true }
            guard !present.connected else { return false }
            // From the later of the last change and the disconnect: heads that were stable for
            // the whole window while the peer was connected are not stale the moment it drops.
            let since = [hydrangeaHeadsReceivedAt[peer], hydrangeaDisconnectedAt[peer]]
                .compactMap { $0 }.max() ?? now
            return since.duration(to: now) > Self.hydrangeaHeadsReceivedRetention
        }
        for peer in hydrangeaHeadsReceivedAt.keys where hydrangeaHeadsReceived[peer] == nil {
            hydrangeaHeadsReceivedAt[peer] = nil
        }
        for peer in hydrangeaDisconnectedAt.keys where presence[peer] == nil {
            hydrangeaDisconnectedAt[peer] = nil
        }
        guard !drop.isEmpty else { return nil }
        var pruned = hydrangeaHeadsReceived
        for peer in drop {
            pruned[peer] = nil
            hydrangeaHeadsReceivedAt[peer] = nil
        }
        return pruned
    }

    /// One page-in per lane and head, whoever asks; a completed head goes to the head observer.
    @discardableResult
    func startRetainedRootsPageIn(
        _ head: HydrangeaHead, from deviceID: String, deliverPartialOnFailure: Bool,
        known: [HydrangeaRetainedRestoreRoot] = []
    ) -> Task<HydrangeaHead?, Never> {
        let key = [
            head.key.projectUUID.uuidString, head.key.stream.rawValue, head.key.sessionID ?? "",
            head.ownerDeviceID ?? "", head.manifestID,
        ].joined(separator: "|")
        if let running = retainedRootsPageIns[key] { return running }
        let task = Task { [weak self] () -> HydrangeaHead? in
            guard let self else { return nil }
            return await self.runRetainedRootsPageIn(
                head, key: key, from: deviceID, deliverPartialOnFailure: deliverPartialOnFailure,
                known: known)
        }
        retainedRootsPageIns[key] = task
        return task
    }

    private func runRetainedRootsPageIn(
        _ head: HydrangeaHead, key: String, from deviceID: String, deliverPartialOnFailure: Bool,
        known: [HydrangeaRetainedRestoreRoot]
    ) async -> HydrangeaHead? {
        let lane = HydrangeaStoredHeadKey(head: head)
        let roots = await pageInRetainedRoots(
            for: head, known: known.isEmpty ? retainedRootsCache[lane] ?? [] : known,
            from: deviceID)
        retainedRootsPageIns[key] = nil
        let completed = roots.flatMap { HydrangeaRetentionRoots.expanded(head, roots: $0) }
        // A newer head of the lane arrived while this one paged: delivering this one now would
        // hand the observer an older head after a newer one, and caching it would replace the
        // newer list.
        if let newest = retainedRootsNewest[lane], (head.ownerGeneration, head.snapshotSeq) < newest {
            return nil
        }
        if let completed {
            rememberRetainedRoots(completed.retention?.retainedRestoreRoots ?? [], lane: lane)
        }
        if let observer = hydrangeaHeadObserver {
            if let completed {
                Task { await observer(completed, deviceID) }
            } else if deliverPartialOnFailure {
                Task { await observer(head, deviceID) }
            }
        }
        return completed
    }

    /// A bounded head's full retained-root list from `deviceID`'s `org.hydrangea.retention.roots`
    /// view, validated against the head's count and digest; nil when the peer cannot serve it (not
    /// connected, no live views, a head it no longer holds), the connection drops, the view goes
    /// `retainedRootsIdleDeadline` without a frame, or the pages do not reproduce the digest.
    /// `known` is the list the caller already holds for the lane: the host then skips whatever
    /// prefix of it still matches. This is the coordinator's `PeerTransport.fetchRetainedRoots`.
    ///
    /// Answered from `retainedRootsCache` when the lane's last list completes the head, else
    /// through the same one-per-lane-and-head page-in a reply or a push starts
    /// (`startRetainedRootsPageIn`): a coordinator asking for what a heads reply already has in
    /// flight shares that view instead of paging the same ~15 MB again, and the list it fetches
    /// fills the cache for the next head.
    public func fetchHydrangeaRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot] = [],
        from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        guard HydrangeaRetentionRoots.isPartial(head) else { return nil }
        noteRetainedRootsPosition(head)
        if let completed = completedFromRetainedRootsCache(head) {
            return completed.retention?.retainedRestoreRoots
        }
        let pageIn = startRetainedRootsPageIn(
            head, from: deviceID, deliverPartialOnFailure: false, known: known)
        return await pageIn.value?.retention?.retainedRestoreRoots
    }

    /// The view read behind every page-in: opens the lane's roots view on `deviceID` and
    /// assembles the list from it, closing the view however the read ends.
    private func pageInRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot], from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        guard HydrangeaRetentionRoots.isPartial(head), let retention = head.retention,
            let count = retention.retainedRestoreRootCount
        else { return nil }
        let haveCount = min(known.count, count - retention.retainedRestoreRoots.count)
        let params = HydrangeaRetentionRootsParams(
            key: head.key, writerDeviceID: head.ownerDeviceID, manifestID: head.manifestID,
            haveCount: haveCount > 0 ? haveCount : nil,
            haveDigest: haveCount > 0 ? HydrangeaRetentionRoots.digest(known[..<haveCount]) : nil)
        guard let paramsValue = try? JSONValue(parsing: ProtocolJSON.encode(params)),
            let view = try? await openLiveView(
                namespace: HydrangeaRetentionRootsChannel.namespace, sessionID: nil,
                params: paramsValue, on: deviceID)
        else { return nil }
        let progress = RetainedRootsViewProgress()
        let idle = retainedRootsIdleDeadline
        let watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: idle)
                guard !Task.isCancelled else { return }
                if progress.idle(atLeast: idle) {
                    await view.close()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        let roots = await readRetainedRootsView(
            view, progress: progress, head: head, known: known, haveCount: haveCount)
        // Closed whatever ended the read (a mismatch, a failure, a cancelled task, the idle
        // watchdog): an open view keeps its producer paging for a reader that is gone. A view
        // the host already completed has nothing left to close.
        await view.close()
        return roots
    }

    private func readRetainedRootsView(
        _ view: LiveView, progress: RetainedRootsViewProgress, head: HydrangeaHead,
        known: [HydrangeaRetainedRestoreRoot], haveCount: Int
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        var header: HydrangeaRetentionRootsHeader?
        var middle: [HydrangeaRetainedRestoreRoot] = []
        do {
            for try await frame in view.frames {
                progress.touch()
                switch frame.mode {
                case .replace:
                    // A (re)start: everything held so far is superseded. The host's header must
                    // describe this head and the prefix this client offered, else nothing the
                    // view sends can complete it.
                    guard let decoded = try? frame.body.decoded(
                        as: HydrangeaRetentionRootsHeader.self),
                        Self.retainedRootsHeader(decoded, agreesWith: head, haveCount: haveCount)
                    else { return nil }
                    header = decoded
                    middle = []
                case .append:
                    guard let header,
                        let page = try? frame.body.decoded(as: HydrangeaRetentionRootsPage.self),
                        page.offset == header.start + middle.count, let blob = frame.blob,
                        let roots = try? HydrangeaRetentionRoots.decodePage(blob),
                        middle.count + roots.count <= header.end - header.start
                    else { return nil }
                    middle += roots
                case .event:
                    continue
                }
            }
        } catch {
            return nil
        }
        guard let header,
            let completed = HydrangeaRetentionRoots.assembled(
                head, header: header, known: known, middle: middle)
        else { return nil }
        return completed.retention?.retainedRestoreRoots
    }

    /// Whether a view's header describes `head`: its stated count and digest, its `end` where the
    /// head's own tail begins, and a `start` of 0 or the prefix length this client offered.
    static func retainedRootsHeader(
        _ header: HydrangeaRetentionRootsHeader, agreesWith head: HydrangeaHead, haveCount: Int
    ) -> Bool {
        guard let retention = head.retention, let count = retention.retainedRestoreRootCount,
            let digest = retention.retainedRestoreRootsDigest
        else { return false }
        return header.count == count && header.digest == digest
            && header.end == count - retention.retainedRestoreRoots.count
            && header.start >= 0 && header.start <= header.end
            && (header.start == 0 || (haveCount > 0 && header.start == haveCount))
    }
}
