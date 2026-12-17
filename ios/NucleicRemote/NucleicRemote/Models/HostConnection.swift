import Foundation
import Network
import os
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaTailnet
#if canImport(UIKit)
import UIKit
#endif

/// One phone→Mac connection and its projected state (mesh P3 multiplexer foundation).
///
/// This is the per-host connection engine extracted from `RemoteStore`: it owns the `SyncClient`,
/// the Relay-first candidate chain, reconnect backoff, and the event stream for a single paired
/// Mac, and it keeps that Mac's projection (connectivity, sessions, dashboard, capabilities, …).
/// `RemoteStore` will own one of these per paired host (`[HostID: HostConnection]`), aggregating
/// their state and routing intents to the right one; aggregate concerns (badge, Live Activity,
/// notifications, the single open transcript) are surfaced through `Callbacks` so `RemoteStore`
/// can merge across hosts. A phone in demo mode has no `HostConnection` — demo seeds state directly.
/// One line per direct-upgrade attempt (`DirectAttemptOutcome.logFields`; no addresses), the
/// phone's half of the Macs' `mesh-direct` category.
private let directLog = Logger(subsystem: "xyz.blakeslee.nucleic.remote", category: "mesh-direct")

@MainActor
final class HostConnection {
    /// The Mac this connection targets, by `HostID` (its static-key fingerprint).
    let hostID: String

    // MARK: Projected state (this host's slice of what the phone shows)

    private(set) var hostName: String
    private(set) var connectivity: RemoteStore.Connectivity = .connecting
    private(set) var sessions: [WireSessionSummary] = []
    private(set) var capabilities = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
    private(set) var grantedScope: DeviceScope = .approve
    /// The host's peer facets from its Welcome — which Nucleic live views it serves
    /// (`NucleicViewsFacet`, docs/REMOTE_LIVE_VIEWS.md §5.1).
    private(set) var hostFacets: [String: JSONValue]?
    private(set) var modelCatalog: WireModelCatalog = .empty
    /// This host's Intelligence ladder + currently-resolved routes (SYNC §5.2), from
    /// `Welcome.intelligence` and refreshed by `HostMsg.intelligenceCatalog` as its provider/quota
    /// posture moves. `.empty` until a routing host welcomes us — the composers then keep their
    /// manual model/effort pickers.
    private(set) var intelligenceCatalog: WireIntelligenceCatalog = .empty
    private(set) var dashboard = DashboardSnapshot.empty
    private(set) var meshPeers: [PeerSummary] = []
    /// This host's per-provider install/auth state (remote agent sign-in) — pushed post-hello
    /// and on every change; feeds Settings ▸ Agent Accounts.
    private(set) var agentAuthStatuses: [WireProviderAuthStatus] = []
    /// Whether this connection has already taken its post-hello auth snapshot. The snapshot is
    /// just "how things stand"; every *later* push follows a credential change on that host, which
    /// is the only way this phone learns a sign-in happened somewhere else. Reset per client, so a
    /// reconnect's snapshot is never mistaken for a change.
    private var didReceiveAgentAuthSnapshot = false
    /// This host's credential-sealing X25519 public key, from its post-hello `credentialNeeded`
    /// push — what the phone seals an API key to (REMOTE_AGENT_LOGIN §8). Nil until pushed.
    private(set) var credentialSealingKey: Data?
    /// The live transport, for the "Connected · …" chip.
    private(set) var activeTransport: SyncTransportHint = .lan

    /// The session RemoteStore currently has open on this host, if any — so snapshot/events are only
    /// forwarded (and deduped) for the transcript on screen. Set by RemoteStore on open/close.
    /// Changing which session is open resets the per-session cursor + dedup set (they only make
    /// sense within one transcript).
    var openSessionID: SessionID? {
        didSet {
            guard openSessionID != oldValue else { return }
            openMaxSeq = nil
            seenSeq = []
            transcriptFetchRequestID = nil
            didStartFullFetch = false
        }
    }

    /// The highest event `seq` delivered for the open session — the warm-resubscribe cursor. On a
    /// reconnect we re-subscribe `sinceSeq: openMaxSeq` so the host replays only what we missed
    /// instead of cold-resetting to the 200-event tail (which would truncate a long transcript).
    private var openMaxSeq: UInt64?

    /// The in-flight full-history fetch's request id (mesh full-transcript sync). On open we pull the
    /// *whole* transcript — the cold `subscribe` only returns a 200-event tail — and merge its chunks
    /// into the transcript on screen; replies are matched on this id so a late batch from a previous
    /// open (the session changed underneath us) is dropped. `didStartFullFetch` guards against issuing
    /// it twice — both `open` and the reconnect nudge call `fetchFullTranscript`, but only the first
    /// that finds a live, capable connection actually sends.
    private var transcriptFetchRequestID: String?
    private var didStartFullFetch = false

    /// The in-flight *background* transcript prefetch (one at a time): its request id, target
    /// session, and accumulated chunks. Independent of the open-session fetch above — replies
    /// are matched on this id, so the two flows never mix, and prefetching keeps working while a
    /// different session is open on screen. Driven by RemoteStore, which warms the offline cache
    /// with the result so a never-before-opened session still opens at its end instantly.
    private var prefetchRequestID: String?
    private var prefetchSessionID: SessionID?
    private var prefetchEvents: [AgentEvent] = []

    // MARK: Callbacks up to RemoteStore (aggregate concerns)

    /// How a `HostConnection` talks back to `RemoteStore`. All fire on the main actor.
    struct Callbacks {
        /// This host's projected state changed — refresh the aggregate list/dashboard/chip.
        var didUpdate: () -> Void = {}
        /// The open session's transcript snapshot arrived (only when `openSessionID` matches).
        var openSnapshot: (SessionSnapshot) -> Void = { _ in }
        /// New transcript events for the open session.
        var openEvents: (EventBatch) -> Void = { _ in }
        /// Backfilled history for the open session (the full-transcript fetch). Merged into the
        /// transcript by seq, not appended — these events precede the tail already on screen.
        var openBackfill: (EventBatch) -> Void = { _ in }
        /// The open session was reverted/undone on the owner — drop every event past `throughSeq`
        /// (the one callback that *shrinks* the on-screen transcript). Carries the sessionID so
        /// RemoteStore can confirm it's still the open one before mutating.
        var openReverted: (SessionID, UInt64) -> Void = { _, _ in }
        /// Any session was reverted on the owner (open or not) — fired alongside the truncation
        /// handling so RemoteStore can record the owner's post-revert epoch as applied. That
        /// record is what stops the summary-level missed-revert heal from re-dropping a cache
        /// this live message already truncated precisely.
        var transcriptReverted: (TranscriptReverted) -> Void = { _ in }
        /// A background transcript prefetch finished — everything it fetched (empty when the
        /// host had nothing / the fetch died with the connection). RemoteStore merges it into
        /// the offline cache and starts the next queued prefetch either way.
        var transcriptPrefetched: (SessionID, [AgentEvent]) -> Void = { _, _ in }
        /// The open session's full diff arrived.
        var openDiff: (WireSessionDiff) -> Void = { _ in }
        /// An approval was requested (with the resolved session title) — post the notification and,
        /// if it's the open session, add it to the approval strip.
        var approvalRequested: (ApprovalRequest, String) -> Void = { _, _ in }
        /// Bridged direct: this host can now bridge for the phone's other relay sessions (it came
        /// up off the relay, or its peer list newly shows a target reachable).
        var bridgeCandidateChanged: () -> Void = {}
        /// An approval resolved anywhere — withdraw the notification and clear the strip.
        var approvalResolved: (ApprovalResolved) -> Void = { _ in }
        /// A session became "waiting on you" (for a background notification).
        var sessionBecameWaiting: (WireSessionSummary) -> Void = { _ in }
        /// A non-fatal host error to surface as a transient bubble.
        var wireError: (WireError) -> Void = { _ in }
        /// A pairing handshake succeeded — persist the pinned host record.
        var didPair: (PairedHost) -> Void = { _ in }
        /// A pairing attempt is waiting on the user at the Mac (the handshake completed), or ended
        /// without pairing and has a message for the user; nil clears it. Fired only by a pairing
        /// connection, never by a reconnect.
        var pairingStateChanged: (PairingAttemptState?) -> Void = { _ in }
        /// The mesh roster changed (mesh "join"): a Mac was learned or revoked via gossip — the
        /// registry was updated, so (re)connect to every paired Mac and drop any that left.
        var meshRosterChanged: () -> Void = {}
        /// The embedded Tailscale node's status changed (for Settings).
        var tailnetStatus: (String?, URL?) -> Void = { _, _ in }
        /// A join code this host minted at our request ("add a device to this mesh") — the
        /// `nucleic://pair?d=…` string to show as a QR / copyable code, or nil if it couldn't.
        var pairingCodeReceived: (String?) -> Void = { _ in }
        /// This host forwarded a Mac-pair confirm — a Mac is joining via a code we shared and
        /// wants the user's allow/deny. The phone can approve it (`respondMacPair`).
        var macPairRequested: (WireMacPairRequest) -> Void = { _ in }
        /// The forwarded Mac-pair (by deviceID) was answered/withdrawn — dismiss the prompt.
        var macPairResolved: (String) -> Void = { _ in }
        /// The outcome of a `createProject` this phone sent (CLOUD_RUNTIME §4.3), correlated by
        /// requestID — settle the Add Project sheet (the project row rides the dashboard push).
        var projectCreated: (WireProjectCreated) -> Void = { _ in }
        /// The host's resolved rail ladder for a draft or chat this phone asked about
        /// (`previewIntelligence`), correlated by requestID.
        var intelligencePreview: (WireIntelligencePreview) -> Void = { _ in }
        /// The cursors this connection's `castSubscribe` carries (mesh casting) — the merged
        /// ledger's tips across EVERY origin, so any connected Mac tops up any origin's gap.
        var castCursors: () -> [CastCursor] = { [] }
        /// A live batch of mesh casts from this host — RemoteStore applies it to the merged
        /// ledger (identity dedup absorbs the same cast arriving via N Macs).
        var castsReceived: ([WireCast]) -> Void = { _ in }
        /// One catch-up batch for one (origin, channel) of the cast feed.
        var castCatchUp: (CastCatchUp) -> Void = { _ in }
        /// A mesh-dispatch ack from this host (mesh dispatch) — RemoteStore correlates it by
        /// `requestID` to resume the waiting `dispatchChatToMesh`.
        var chatStarted: (WireChatStarted) -> Void = { _ in }
        /// The account-level synced settings this host advertised — from `Welcome.settings` on
        /// connect and every `HostMsg.settings` broadcast after. RemoteStore adopts it as the
        /// account truth (every paired Mac reports the same value).
        var settingsChanged: (SyncedSettings) -> Void = { _ in }
        /// The consent challenge for a remote agent sign-in this phone began on this host
        /// (docs/REMOTE_AGENT_LOGIN.md) — open the URL and capture the redirect as described.
        var agentLoginChallenge: (WireAgentLoginChallenge) -> Void = { _ in }
        /// The definitive outcome of this phone's sign-in attempt, keyed by requestID.
        var agentLoginResult: (WireAgentLoginResult) -> Void = { _ in }
        /// A credential landed on this host *after* the post-hello snapshot — a sign-in completed
        /// on another device, a mesh mirror, an API key set — carrying the providers that now hold
        /// one. RemoteStore treats it exactly like this phone's own completed sign-in.
        var agentAuthRefreshed: ([AgentLoginProvider]) -> Void = { _ in }
        /// The phone vault changed under this connection — kinds landed from a
        /// `credentialUpdate` or cleared by a mesh-wide deletion. RemoteStore refreshes the
        /// held-kinds mirror the Settings surface reads.
        var credentialsChanged: () -> Void = {}
    }
    private let callbacks: Callbacks

    // MARK: Shared dependencies

    private let identity: DeviceIdentity
    private let discovery: LANDiscovery
    private let pathMonitor: NetworkPathMonitor

    // MARK: Connection machine (moved from RemoteStore, one per host)

    private var client: SyncClient?
    private var eventTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var revalidateTask: Task<Void, Never>?
    private var lanConnectTimeout: Task<Void, Never>?
    /// In-flight LAN-reachability probe (the tailnet/relay → LAN return leg). Nil unless a probe is
    /// running; at most one at a time so repeated path-change events don't stack.
    private var lanUpgradeProbe: Task<Void, Never>?
    /// A successful reachability probe causes one LAN-first authenticated reconnect. If that full
    /// dial falls back to Relay, consume this flag there and proceed to STUN instead of probing the
    /// same accepting-but-unusable endpoint forever.
    private var skipNextLANOptimization = false
    private var reconnectAttempts = 0
    private var seenSeq: Set<UInt64> = []

    // Hydrangea direct (SYNC §3.3): when the current attempt is over the relay, its channel is
    // wrapped in a `MultipathFrameChannel` so a background hole punch can migrate the session
    // off the relay. `directBox` routes the host's `directAnswer`/`directGo`/`directDecline`
    // replies to the driver; `directTask` is the background upgrade attempt.
    private var directMux: MultipathFrameChannel?
    private var directBox: DirectReplyBox?
    private var directTask: Task<Void, Never>?
    /// Poked on a network path change so the session-long driver retries soon (plan D2).
    private var directTrigger: DirectUpgradeTrigger?
    private var directEnabled: Bool { DirectPathSetting.enabled() }
    /// The latest direct-upgrade attempt on the current relay session: why it is still on the
    /// relay, or which kind of path it went direct over. Shown in Mesh Info; cleared with the
    /// session.
    private(set) var directOutcome: DirectAttemptOutcome?

    // Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3).
    /// The host's full device id from its welcome (`hostID` is the 16-hex fingerprint); bridge
    /// verbs name devices by the full id.
    private(set) var fullHostID: String?
    /// Streams this phone opens through this host when it serves as the bridge, and replies to
    /// offers this phone made to it as a target. Present while connected to a host that
    /// advertises `canBridge`.
    private(set) var bridgeTable: BridgeStreamTable?
    private(set) var bridgeOfferBox: BridgeOfferReplyBox?
    /// Set by `RemoteStore`: one bridge attempt for this connection's relay session through
    /// another of the phone's connections (the session driver's fallback after a failed punch).
    var bridgeFallback: (@MainActor (HostConnection, MultipathFrameChannel, Int) async -> DirectAttemptOutcome?)?
    /// The bridge Mac this session's frames ride through right now, nil when they ride the relay,
    /// LAN, Tailnet or a punched path.
    var activeBridgeDeviceID: String? {
        activeTransport == .direct ? directMux?.directLegBridgeDeviceID : nil
    }

    /// The relay's short-lived connection token, cached for reuse across reconnects. The token is a
    /// stateless HMAC bearer that isn't enforced single-use (`handleRelay` re-verifies it every
    /// upgrade with no per-token state), so within its TTL a reconnect reuses it and skips the
    /// `/v1/relay/connect` POST — a cold TLS round-trip to Cloudflare that dominates the reconnect
    /// after an iOS lock (the app was suspended and the socket silently died). Invalidated when the
    /// host reissues the relay membership (the room may move) or when a reused token is refused at
    /// the upgrade. Survives `teardown()` on purpose — reuse across the very reconnect it triggers
    /// is the point.
    private var relayConnectionToken: RelayAPI.MintedConnectionToken?

    private enum TransportAttempt {
        case lan(NWEndpoint)
        case tailnet(host: String, port: UInt16)
        /// Hydrangea Relay (mesh P2) — the immediate baseline whenever admission is available.
        case relay(base: URL, membershipToken: String)
    }

    private struct ConnectPlan {
        var remaining: [TransportAttempt]
        let hostStaticKey: Data
        let mode: SyncClient.Mode
        let deviceID: String
        let pairingPayload: PairingPayload?
    }
    private var connectPlan: ConnectPlan?

    /// How long a pairing attempt waits for the user's answer at the Mac once the handshake has
    /// completed. 10 s above the Mac's 120 s limit on a pending ask, so the Mac's own decline
    /// normally arrives first; the same figure a joining Mac uses for its pairing handshake.
    private static let pairingAnswerWait: Duration = .seconds(130)
    /// Watches a pairing attempt: polls for the completed handshake, then holds the answer wait.
    /// One task for both phases, so every exit cancels it in one place (`teardownClient`).
    private var pairingAnswerTask: Task<Void, Never>?
    /// True from the moment the handshake completed until the attempt is answered, ended or torn
    /// down — the window in which `RemoteStore.pairingAttempt` reads `.awaitingAnswer`.
    private var isAwaitingPairingAnswer = false

    init(
        hostID: String, hostName: String,
        identity: DeviceIdentity, discovery: LANDiscovery, pathMonitor: NetworkPathMonitor,
        callbacks: Callbacks
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.identity = identity
        self.discovery = discovery
        self.pathMonitor = pathMonitor
        self.callbacks = callbacks
    }

    // MARK: - Connect (pair / reconnect)

    /// Pair from a scanned QR (SYNC §4.2): try the QR's transports in order, run XXpsk0, and on
    /// success pin the host key for future IK reconnects.
    func pair(with payload: PairingPayload) {
        teardown()
        connectivity = .connecting
        hostName = payload.hostName
        callbacks.didUpdate()
        guard let hint = payload.transportHint else {
            fail("This pairing code needs a newer version of Nucleic Remote.")
            return
        }
        let candidates = buildCandidates(
            fingerprint: payload.hostStaticKey.fingerprintHex,
            lanHost: payload.lanHost, lanPort: payload.lanPort,
            tailnet: hint == .tailnet ? (payload.tailnetHost, payload.tailnetPort) : nil,
            relay: (payload.relayMembershipToken, payload.relayURL))
        guard !candidates.isEmpty else {
            fail(hint == .tailnet && !TailnetSupport.isBuiltIn
                ? TailnetError.notBuiltIn.errorDescription ?? "Tailscale support isn't built in"
                : "No Mac found on this network")
            return
        }
        connectPlan = ConnectPlan(
            remaining: candidates, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: IdentityStore.deviceID(),
            pairingPayload: payload)
        _ = tryNextCandidate()
    }

    /// Reconnect to the pinned host using IK. Candidates are dialed direct-first (LAN, then tailnet)
    /// with Relay as the immediate fallback (see `buildCandidates`). `preferRelay` forces the Relay
    /// baseline first for App-Intent / quick-approve callers; a session that lands on Relay still
    /// upgrades to LAN/STUN in the background once proven. `preferLAN` leads with a LAN endpoint just
    /// proven while a relay session stayed live.
    func reconnect(
        to host: PairedHost, preferRelay: Bool = false, preferLAN: Bool = false
    ) {
        teardown()
        pinnedHost = host
        connectivity = reconnectAttempts == 0 ? .connecting : .reconnecting
        hostName = host.hostName
        callbacks.didUpdate()
        let candidates = buildCandidates(
            fingerprint: host.fingerprint,
            lanHost: host.lanHost, lanPort: host.lanPort,
            tailnet: host.transportHint == .tailnet ? (host.tailnetHost, host.tailnetPort) : nil,
            relay: (host.relayMembershipToken, host.relayURL),
            preferRelay: preferRelay, preferLAN: preferLAN)
        guard !candidates.isEmpty else {
            connectivity = .hostOffline
            callbacks.didUpdate()
            scheduleRetry(host: host)
            return
        }
        connectPlan = ConnectPlan(
            remaining: candidates, hostStaticKey: host.hostStaticKey,
            mode: .reconnect, deviceID: host.deviceID, pairingPayload: nil)
        _ = tryNextCandidate()
    }

    /// The host this connection reconnects to (for its retry loop). Set on `reconnect(to:)`.
    private var pinnedHost: PairedHost?

    private func fail(_ message: String) {
        connectivity = .failed(message)
        callbacks.didUpdate()
    }

    /// Translate a gossiped mesh member (mesh "join") into a pinnable/dialable `PairedHost`. The
    /// member carries the host static key + last-known addresses — everything IK reconnect needs.
    /// No relay token yet (the phone never directly paired this Mac); it's adopted from the host's
    /// `relayMembership` push after the first LAN/tailnet contact, so first contact needs one of
    /// those paths.
    static func pairedHost(from member: MeshMember) -> PairedHost {
        let (lanHost, lanPort) = splitHostPort(member.addresses?.lanHint)
        let tailnetHost = member.addresses?.tailnet
        let hasTailnet = !(tailnetHost?.isEmpty ?? true)
        return PairedHost(
            deviceID: IdentityStore.deviceID(),
            hostName: member.label,
            hostStaticKey: member.staticPublicKey,
            fingerprint: member.staticPublicKey.fingerprintHex,
            lanHost: lanHost, lanPort: lanPort,
            transport: (hasTailnet ? SyncTransportHint.tailnet : .lan).rawValue,
            tailnetHost: hasTailnet ? tailnetHost : nil,
            // The sync port on a tailnet is fixed protocol-wide (SyncTransportSetting.tailnetPort);
            // a gossiped address carries only the IP.
            tailnetPort: hasTailnet ? 43_753 : nil,
            relayRoomID: member.addresses?.relayRoomID,
            relayMembershipToken: nil, relayURL: nil,
            addressesUpdatedAt: member.addresses?.updatedAt)
    }

    /// Whether the dialable endpoints of a gossiped record differ from the one on file — the
    /// signal that a known Mac must be re-dialed (its LAN port, tailnet IP, or relay room moved).
    /// Ignores relay *credentials* (token/URL), which `mergePairedHost` preserves and which don't
    /// change where the Mac is reached.
    private static func dialableAddressChanged(from existing: PairedHost, to incoming: PairedHost) -> Bool {
        existing.lanHost != incoming.lanHost
            || existing.lanPort != incoming.lanPort
            || existing.tailnetHost != incoming.tailnetHost
            || existing.tailnetPort != incoming.tailnetPort
            || existing.relayRoomID != incoming.relayRoomID
    }

    /// Split a "host:port" hint (last-colon split so a bracketed IPv6 host survives).
    private static func splitHostPort(_ hint: String?) -> (String?, UInt16?) {
        guard let hint, let colon = hint.lastIndex(of: ":"),
              let port = UInt16(hint[hint.index(after: colon)...]) else { return (nil, nil) }
        var host = String(hint[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host.isEmpty ? nil : host, port)
    }

    private func buildCandidates(
        fingerprint: String?, lanHost: String?, lanPort: UInt16?,
        tailnet: (host: String?, port: UInt16?)?,
        relay: (membershipToken: String?, url: String?)? = nil,
        preferRelay: Bool = false, preferLAN: Bool = false
    ) -> [TransportAttempt] {
        let relayCandidate: TransportAttempt? = {
            guard let relay, let token = relay.membershipToken, !token.isEmpty else { return nil }
            return .relay(base: RelayAPI.baseURL(relay.url), membershipToken: token)
        }()
        var directCandidates: [TransportAttempt] = []
        // Only offer LAN when the device actually has a LAN-capable path (Wi-Fi/wired). On cellular
        // the pinned `lanHost:lanPort` is unreachable, so including it here would just burn the
        // connect timeout before falling through — skip it and dial tailnet/relay immediately.
        if pathMonitor.canUseLAN,
           let endpoint = discovery.endpoint(forFingerprint: fingerprint, lanHost: lanHost, lanPort: lanPort) {
            directCandidates.append(.lan(endpoint))
        }
        if let tailnet, let host = tailnet.host, let port = tailnet.port, TailnetSupport.isBuiltIn {
            directCandidates.append(.tailnet(host: host, port: port))
        }
        // Ordering (SYNC_PROTOCOL §3.2, revised for LAN latency). Dial the DIRECT candidates
        // (LAN, then tailnet) FIRST and keep Relay as the immediate fallback, so a co-located Mac
        // connects in well under a second instead of paying a Cloudflare round-trip (token mint +
        // WebSocket + a Noise handshake *through* the relay) before LAN is even attempted. Placing
        // Relay first — the previous behavior — is what made LAN connects slow: dialing is serial
        // (`tryNextCandidate`), so a relay attempt that stalls (up to the 10s handshake watchdog when
        // the host isn't yet in the room, or ~25s of token-mint + WS timeouts if the relay is slow)
        // blocked LAN entirely even though the Mac was one hop away. An unreachable pinned LAN
        // address does NOT re-introduce a stall here: `NWFrameChannel` fast-fails a `.waiting` socket
        // (see NWFrameChannel), so the chain drops straight to Relay and the off-network case stays
        // quick too.
        //
        // Two cases still lead with Relay:
        //  • `preferRelay` — App-Intent / Live-Activity quick-approve, where a dependable relay
        //    baseline beats shaving the LAN round-trip (no user is watching a spinner).
        //  • no direct candidate at all (cellular) — Relay is the only option regardless.
        // `preferLAN` (a LAN endpoint just proven while a relay session stayed live) still leads
        // with LAN, Relay immediately behind it. A session that lands on Relay upgrades to LAN/STUN
        // in the background via `optimizeRelayConnection` once proven.
        if preferRelay, let relayCandidate {
            return [relayCandidate] + directCandidates
        }
        if preferLAN, let first = directCandidates.first,
           case .lan = first, let relayCandidate {
            return [first, relayCandidate] + Array(directCandidates.dropFirst())
        }
        guard let relayCandidate else { return directCandidates }
        return directCandidates.isEmpty ? [relayCandidate] : directCandidates + [relayCandidate]
    }

    private func tryNextCandidate() -> Bool {
        guard var plan = connectPlan, !plan.remaining.isEmpty else { return false }
        let next = plan.remaining.removeFirst()
        connectPlan = plan
        attempt(next, plan: plan)
        return true
    }

    private func attempt(_ candidate: TransportAttempt, plan: ConnectPlan) {
        teardownClient()
        switch candidate {
        case .lan(let endpoint):
            activeTransport = .lan
            let channel = makeChannel(endpoint)
            lanConnectTimeout?.cancel()
            lanConnectTimeout = Task { [weak channel] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let channel, !channel.isReady else { return }
                channel.close()
            }
            startClient(
                channel: channel, hostStaticKey: plan.hostStaticKey,
                mode: plan.mode, deviceID: plan.deviceID, pairingPayload: plan.pairingPayload)
            if let payload = plan.pairingPayload, let client {
                watchPairingHandshake(client: client, channel: channel, hostName: payload.hostName)
            }
        case .tailnet(let host, let port):
            activeTransport = .tailnet
            connectTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let channel = try await self.tailnetChannel(host: host, port: port)
                    guard !Task.isCancelled else { channel.close(); return }
                    self.startClient(
                        channel: channel, hostStaticKey: plan.hostStaticKey,
                        mode: plan.mode, deviceID: plan.deviceID, pairingPayload: plan.pairingPayload)
                    if let payload = plan.pairingPayload, let client = self.client {
                        self.watchPairingHandshake(
                            client: client, channel: channel, hostName: payload.hostName)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.asyncAttemptFailed(error, isPairing: plan.pairingPayload != nil)
                }
            }
        case .relay(let base, let membershipToken):
            activeTransport = .relay
            connectTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let relayChannel = try await self.dialRelay(
                        base: base, membershipToken: membershipToken)
                    guard !Task.isCancelled else { relayChannel.close(); return }
                    // Wrap the relay leg in the multipath mux (passthrough until armed at
                    // `.ready`) so the session can migrate to a hole-punched direct path.
                    let channel: any FrameChannel
                    if self.directEnabled {
                        let mux = MultipathFrameChannel(primary: relayChannel)
                        self.directMux = mux
                        channel = mux
                    } else {
                        self.directMux = nil
                        channel = relayChannel
                    }
                    // A room with no live host swallows frames silently until presence says
                    // otherwise — bound the handshake like the LAN path does.
                    self.lanConnectTimeout?.cancel()
                    self.lanConnectTimeout = Task { [weak self, weak relayChannel] in
                        try? await Task.sleep(for: .seconds(10))
                        guard !Task.isCancelled, let self, !self.connectivity.isLive else { return }
                        // A pairing handshake that completed in the last moments is a Mac waiting
                        // on its user, not a dead room: leave it to `watchPairingHandshake`, which
                        // sees the same handshake on its next poll.
                        if plan.pairingPayload != nil, let client = self.client,
                           await client.handshakeHash() != nil { return }
                        relayChannel?.close()
                    }
                    self.startClient(
                        channel: channel, hostStaticKey: plan.hostStaticKey,
                        mode: plan.mode, deviceID: plan.deviceID, pairingPayload: plan.pairingPayload)
                    if let payload = plan.pairingPayload, let client = self.client {
                        self.watchPairingHandshake(
                            client: client, channel: channel, hostName: payload.hostName)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.asyncAttemptFailed(error, isPairing: plan.pairingPayload != nil)
                }
            }
        }
    }

    /// Watch a pairing attempt (never a reconnect) for the point where the Mac is waiting on its user.
    ///
    /// The Noise handshake needs the Mac to answer, and the Mac asks the user only after the
    /// handshake and the `Hello`, so once `handshakeHash()` is non-nil the code was accepted, the
    /// Mac is live, and what remains is the user's answer. Before that point the transports keep
    /// their own limits (the relay's 10 s bound for a dead room). From then on:
    /// - the remaining candidates are dropped, so a decline can't be followed by a second ask on
    ///   another path;
    /// - the connect watchdog is cancelled and the store is told the phone is waiting;
    /// - the attempt may run for `pairingAnswerWait` before it is abandoned and the channel closed.
    /// A `Welcome`, a sealed refusal, a close, Cancel and teardown all end it from elsewhere
    /// (`handle`, `teardownClient`).
    private func watchPairingHandshake(
        client: SyncClient, channel: any FrameChannel, hostName: String
    ) {
        pairingAnswerTask?.cancel()
        pairingAnswerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.client === client, !self.connectivity.isLive else { return }
                if await client.handshakeHash() != nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, let self, self.client === client,
                  !self.connectivity.isLive else { return }
            self.connectPlan?.remaining = []
            self.lanConnectTimeout?.cancel(); self.lanConnectTimeout = nil
            self.isAwaitingPairingAnswer = true
            self.callbacks.pairingStateChanged(.awaitingAnswer(hostName: hostName))
            try? await Task.sleep(for: Self.pairingAnswerWait)
            guard !Task.isCancelled, self.client === client, !self.connectivity.isLive,
                  self.isAwaitingPairingAnswer else { return }
            let text = "No answer from \(hostName). Scan the code again to try again."
            self.isAwaitingPairingAnswer = false
            self.pairingAnswerTask = nil
            self.connectPlan = nil
            self.connectivity = .failed(text)
            self.callbacks.pairingStateChanged(.ended(text))
            self.callbacks.didUpdate()
            channel.close()
        }
    }

    /// The connection ended or failed while the phone waited for the Mac's user, with nothing said
    /// about why (the socket dropped, the transport failed, or the app was suspended). Say so, with
    /// a message the user can act on; a failure already recorded keeps its text. A no-op unless the
    /// phone was waiting, so a reconnect never reports into a pairing attempt.
    private func endPairingWaitWithoutAnswer() {
        guard isAwaitingPairingAnswer else { return }
        let text: String
        if case .failed(let message) = connectivity {
            text = message
        } else {
            text = "Couldn't connect to your Mac — check that it's reachable, then scan again."
            connectivity = .failed(text)
        }
        pairingAnswerTask?.cancel(); pairingAnswerTask = nil
        isAwaitingPairingAnswer = false
        callbacks.pairingStateChanged(.ended(text))
    }

    /// Open the relay socket, reusing a cached connection token whenever one is still comfortably
    /// valid so the common reconnect (back from a lock, on the same relay room) skips the
    /// `/v1/relay/connect` POST. On a cold cache it mints — and caches — a fresh token. If a reused
    /// token is refused at the upgrade (expired under our margin, or the membership rotated), it
    /// drops the cache and mints once before propagating the failure to the candidate/retry loop.
    private func dialRelay(base: URL, membershipToken: String) async throws -> RelayFrameChannel {
        // Reuse only with enough slack that the token outlives the handshake it's about to gate;
        // a token about to expire mid-handshake would just force the re-mint below anyway.
        if let cached = relayConnectionToken, cached.expiresAt.timeIntervalSinceNow > 15 {
            do {
                return try await RelayFrameChannel.dial(base: base, connectionToken: cached.token)
            } catch {
                // Teardown cancelled us — don't burn a mint on the way out.
                if Task.isCancelled { throw error }
                // The reused token was refused or its socket failed; drop it and try a fresh one.
                relayConnectionToken = nil
            }
        }
        let minted = try await RelayAPI.mintConnectionToken(base: base, membershipToken: membershipToken)
        relayConnectionToken = minted
        return try await RelayFrameChannel.dial(base: base, connectionToken: minted.token)
    }

    /// A candidate that dials asynchronously (tailnet, relay) failed before producing a
    /// channel — fall through to the next candidate or schedule a retry.
    private func asyncAttemptFailed(_ error: Error, isPairing: Bool) {
        if tryNextCandidate() { return }
        if isPairing {
            fail(error.localizedDescription)
            return
        }
        switch error {
        case TailnetError.notBuiltIn, TailnetError.notConfigured:
            fail(error.localizedDescription)
        case RelayAPI.Error.membershipRejected:
            // The relay refused this device's credential (revoked: 403, stale or unknown: 401).
            // Say so rather than "No devices reachable": the Mac is up and in its room, and the
            // remedy (reconnect over LAN once, or pair again) is the user's. Keep retrying, since
            // the next LAN contact refreshes the credential and the relay then admits it.
            connectivity = .failed(error.localizedDescription)
            callbacks.didUpdate()
            scheduleRetry(host: pinnedHost)
        default:
            connectivity = .hostOffline
            callbacks.didUpdate()
            scheduleRetry(host: pinnedHost)
        }
    }

    private func startClient(
        channel: any FrameChannel, hostStaticKey: Data, mode: SyncClient.Mode,
        deviceID: String, pairingPayload: PairingPayload?
    ) {
        let client = SyncClient(
            channel: channel, identity: identity, hostStaticKey: hostStaticKey,
            mode: mode, deviceID: deviceID,
            deviceLabel: IdentityStore.deviceName(), pushToken: PushRegistrar.shared.tokenHex,
            // Our own bundle id is the exact APNs topic the relay must address; per-channel
            // TestFlight builds are suffixed (…`.canary`), so a hardcoded topic would `BadTopic`.
            pushTopic: Bundle.main.bundleIdentifier,
            releaseChannel: BuildInfo.current.channel.releaseChannel,
            // Mesh "join": advertise roster gossip so a host pushes its group view — the phone
            // then auto-learns and connects to every Mac in the mesh, not just the one it scanned.
            // Also offer this phone as a low-tier AFM executor (HYDRANGEA_RUNNER §5) when the
            // OS has Foundation Models — a runner host's mesh queue may place background work
            // here; the interactive tiers stay on desktop-class devices by the queue's rules.
            clientCaps: WireClientCapabilities(
                mesh: 1, canSyncRoster: true,
                canProvideIntelligence: PhoneIntelligenceExecutor.isSupported,
                intelligenceProfile: PhoneIntelligenceExecutor.profile,
                // Mesh casting: receive the activity feed / messages / runner presence.
                canCast: true,
                // Hydrangea direct (SYNC §3.3): this phone runs the relay→direct upgrade.
                canDirectConnect: directEnabled,
                // Orchestra workers are presented in their supervisor's composer: ask the host for the
                // whole spawn tree's requests in a subscribe snapshot, and to route a worker's
                // approval to us while we view its supervisor (`treePendingApprovals`).
                canServeTreeApprovals: true,
                // Remote panels (docs/REMOTE_LIVE_VIEWS.md): the Shell view opens live views.
                canReceiveLiveViews: true))
        self.client = client
        consume(client, pairingPayload: pairingPayload)
    }

    private func tailnetChannel(host: String, port: UInt16) async throws -> FDFrameChannel {
        guard TailnetSupport.isBuiltIn else { throw TailnetError.notBuiltIn }
        let config = Self.phoneTailnetConfig()
        callbacks.tailnetStatus("Starting…", nil)
        let watcher = Task { [weak self] in
            for await status in await TailnetNode.shared.statusStream() {
                guard let self, !Task.isCancelled else { break }
                var loginURL: URL?
                if case .needsLogin(let url) = status, let u = URL(string: url) {
                    loginURL = u
                    // Eject to Safari only for user-initiated pairing (the user is watching).
                    if self.connectPlan?.pairingPayload != nil {
                        UIApplication.shared.open(u, options: [:], completionHandler: nil)
                    }
                }
                self.callbacks.tailnetStatus(status.label, loginURL)
            }
        }
        defer {
            watcher.cancel()
            callbacks.tailnetStatus(nil, nil)
        }
        do {
            try await TailnetNode.shared.ensureRunning(config: config)
        } catch TailnetError.timedOut(let message) {
            callbacks.tailnetStatus(await TailnetNode.shared.status.label, nil)
            throw TailnetError.notConfigured(message)
        } catch {
            callbacks.tailnetStatus(await TailnetNode.shared.status.label, nil)
            throw error
        }
        callbacks.tailnetStatus(await TailnetNode.shared.status.label, nil)
        return try await TailnetNode.shared.dial(host: host, port: port)
    }

    private static func phoneTailnetConfig() -> TailnetConfig {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nucleic", isDirectory: true)
            .appendingPathComponent("tailnet", isDirectory: true)
        return TailnetConfig(
            hostName: TailnetConfig.nodeName(for: IdentityStore.deviceName()),
            stateDirectory: base)
    }

    private func makeChannel(_ endpoint: NWEndpoint) -> NWFrameChannel {
        let channel = NWFrameChannel(endpoint: endpoint)
        channel.onFailed = { [weak self] error in
            Task { @MainActor in self?.handleTransportFailure(error) }
        }
        return channel
    }

    private func handleTransportFailure(_ error: String) {
        guard !connectivity.isLive else { return }
        guard connectPlan?.remaining.isEmpty != false else { return }
        connectivity = .failed(RemoteStore.friendlyTransportError(error))
        callbacks.didUpdate()
    }

    // MARK: - Event stream

    private func consume(_ client: SyncClient, pairingPayload: PairingPayload?) {
        eventTask = Task { [weak self] in
            let stream = await client.start()
            for await event in stream {
                guard let self, self.client === client else { break }
                await self.handle(event, pairingPayload: pairingPayload)
            }
        }
    }

    private func handle(_ event: SyncClient.Event, pairingPayload: PairingPayload?) async {
        switch event {
        case .connecting:
            break
        case .ready(let welcome):
            reconnectAttempts = 0
            connectPlan = nil
            // Answered: the Mac welcomed this phone, so the wait is over. Only a pairing attempt
            // reports the clear — another connection's reconnect must not wipe its state.
            pairingAnswerTask?.cancel(); pairingAnswerTask = nil
            isAwaitingPairingAnswer = false
            if pairingPayload != nil { callbacks.pairingStateChanged(nil) }
            connectivity = .connected(activeTransport)
            hostName = welcome.host.hostName
            fullHostID = welcome.host.hostID
            hostFacets = welcome.host.appFacets
            capabilities = welcome.capabilities
            await installBridge(welcome: welcome)
            grantedScope = welcome.grantedScope
            modelCatalog = welcome.modelCatalog
            intelligenceCatalog = welcome.intelligence
            // Adopt the host's account-level synced settings (relay-approvals opt-in, …). A host
            // that predates the field omits it, and we keep whatever we already had.
            if let settings = welcome.settings { callbacks.settingsChanged(settings) }
            if let payload = pairingPayload, let hostKey = await client?.hostKey() {
                let paired = PairedHost(
                    deviceID: IdentityStore.deviceID(), hostName: welcome.host.hostName,
                    hostStaticKey: hostKey, fingerprint: hostKey.fingerprintHex,
                    lanHost: payload.lanHost, lanPort: payload.lanPort,
                    transport: payload.transport, tailnetHost: payload.tailnetHost,
                    tailnetPort: payload.tailnetPort,
                    relayRoomID: payload.relayRoomID,
                    relayMembershipToken: payload.relayMembershipToken,
                    relayURL: payload.relayURL)
                pinnedHost = paired
                callbacks.didPair(paired)
            }
            callbacks.didUpdate()
            if activeTransport == .relay, let client {
                optimizeRelayConnection(welcome: welcome, client: client)
            } else {
                skipNextLANOptimization = false
            }
            send(.listSessions)
            send(.listDashboard)
            // Mesh casting: subscribe with the merged ledger's cursors (every origin we hold) —
            // this host serves the gaps for its own casts AND any peer's casts it mirrors, so a
            // phone converges even when a cast's origin is offline.
            if welcome.capabilities.canCast {
                send(.castSubscribe(CastSubscribe(cursors: callbacks.castCursors())))
            }
            // Credential mesh, phone as HOLDER: tell a host that ingests sealed credentials
            // what this phone can provide — descriptors, deletion tombstones, and the sealing
            // key rotations get mirrored back to (never secret bytes). Same post-welcome slot
            // as the Mac's PeerClient gossip.
            if welcome.capabilities.canReceiveSealedCredentials {
                gossipCredentialManifest()
            }
            // Warm-resubscribe from what we already have, so a reconnect on a long transcript replays
            // only the gap rather than snapping back to the host's 200-event tail.
            if let id = openSessionID {
                send(.subscribe(Subscribe(sessionID: id, sinceSeq: openMaxSeq, verbosity: .full)))
                // Also pull full history — the subscribe above only replays the tail (or, on a warm
                // reconnect, the missed gap). No-op after the first open of this session, so an
                // ordinary reconnect keeps the transcript on screen instead of refetching it.
                fetchFullTranscript(id)
            }
        case .sessionList(let list):
            sessions = list
            callbacks.didUpdate()
        case .sessionUpdated(let summary):
            let previous: WireSessionSummary?
            if let i = sessions.firstIndex(where: { $0.sessionID == summary.sessionID }) {
                previous = sessions[i]
                sessions[i] = summary
            } else {
                previous = nil
                sessions.append(summary)
            }
            // A `.waitingBackground` turn is parked on an armed monitor, not on the user, so it
            // must not fire the needs-you notification — each monitor tick's re-invoked turn would
            // otherwise re-alert. It settles at `.awaitingInput` like any other turn end, so gate
            // on the disposition explicitly.
            let becameWaiting = summary.status == .awaitingInput
                && previous?.status != .awaitingInput
                && summary.disposition != .waitingBackground
            // A worker finishing a turn is its supervisor's business, not a notification of its own.
            if becameWaiting, !summary.archived, !summary.isOrchestraWorker {
                callbacks.sessionBecameWaiting(summary)
            }
            callbacks.didUpdate()
        case .dashboard(let snapshot):
            dashboard = snapshot
            callbacks.didUpdate()
        case .snapshot(let snapshot):
            guard snapshot.summary.sessionID == openSessionID else { break }
            // A snapshot may be a fresh open (tail window) or a warm-resubscribe delta; either way
            // union its seqs into the dedup set and advance the cursor. RemoteStore merges the events
            // into the transcript rather than replacing, so an existing transcript isn't truncated.
            seenSeq.formUnion(snapshot.recentEvents.map(\.seq))
            if let maxSeq = snapshot.recentEvents.map(\.seq).max() { openMaxSeq = max(openMaxSeq ?? 0, maxSeq) }
            callbacks.openSnapshot(snapshot)
        case .events(let batch):
            guard batch.sessionID == openSessionID else { break }
            let fresh = batch.events.filter { !seenSeq.contains($0.seq) }
            for e in fresh { seenSeq.insert(e.seq) }
            if let maxSeq = batch.events.map(\.seq).max() { openMaxSeq = max(openMaxSeq ?? 0, maxSeq) }
            if !fresh.isEmpty { callbacks.openEvents(EventBatch(sessionID: batch.sessionID, events: fresh)) }
        case .approvalRequested(let req):
            let title = sessions.first { $0.sessionID == req.sessionID }?.title ?? "Approval"
            callbacks.approvalRequested(req, title)
        case .approvalResolved(let resolved):
            callbacks.approvalResolved(resolved)
        case .sessionDiff(let diff):
            guard diff.sessionID == openSessionID else { break }
            callbacks.openDiff(diff)
        case .peerList(let peers):
            // Bridged direct: only a target newly reachable through this host is a change worth
            // a retry (each bridge attempt re-requests peer lists, so any list would loop).
            func bridgeable(_ list: [PeerSummary]) -> Set<String> {
                Set(list.filter { $0.online && $0.bridgeTransport != nil }.map(\.deviceID))
            }
            let newlyBridgeable = !bridgeable(peers).subtracting(bridgeable(meshPeers)).isEmpty
            meshPeers = peers
            callbacks.didUpdate()
            if newlyBridgeable, bridgeTable != nil, activeTransport != .relay {
                callbacks.bridgeCandidateChanged()
            }
        case .meshRoster(let push):
            // Mesh "join": the host gossiped its group view. Auto-learn every Mac member into the
            // paired-hosts registry (so the multiplexer connects to all of them), and drop any the
            // group revoked. Phone members are ignored — a phone doesn't dial other phones.
            var changed = false
            for member in push.members where member.kind == .mac || member.capabilities.canHost {
                // A mac deviceID is `sha256(staticPublicKey)`; reject a forged (id, key) pair.
                guard DeviceIdentity.hostID(ofStaticKey: member.staticPublicKey) == member.deviceID
                else { continue }
                let fingerprint = member.staticPublicKey.fingerprintHex
                guard fingerprint != self.hostID else { continue }  // that's the Mac we're on
                let incoming = Self.pairedHost(from: member)
                let existing = IdentityStore.pairedHost(id: fingerprint)
                IdentityStore.mergePairedHost(incoming)
                // Re-dial not only when a Mac is brand-new, but also when a known Mac's dialable
                // address changed — a Mac's LAN port is OS-assigned (`.any`), so it lands on a
                // fresh one every relaunch and re-gossips it. `mergePairedHost` updates the
                // registry in place, but a connection already retrying the dead old address won't
                // pick that up on its own (its retry loop reuses the address it was last handed),
                // so without forcing a fresh reconnect here the phone never reconnects to it.
                //
                // Compare against the POST-merge record, not the raw gossip: the merge deliberately
                // preserves fields the gossip omits (a relay room learned from the host's own
                // `relayMembership` push, stale-vs-fresh address arbitration), so a member gossiped
                // by a Mac that lacks those fields is NOT a change. Comparing pre-merge made every
                // such push read as "changed" forever — a mesh-wide reconnect storm that tore down
                // in-flight handshakes on each gossip wave and pinned connections on "Connecting…".
                let merged = IdentityStore.pairedHost(id: fingerprint)
                if existing == nil
                    || (merged != nil && Self.dialableAddressChanged(from: existing!, to: merged!)) {
                    changed = true
                }
            }
            for tombstone in push.tombstones {
                // fingerprint = first 16 hex of the hostID (sha256 prefix), the registry key.
                let fingerprint = String(tombstone.deviceID.prefix(16))
                if IdentityStore.pairedHost(id: fingerprint) != nil {
                    IdentityStore.removePairedHost(id: fingerprint)
                    changed = true
                }
            }
            if changed { callbacks.meshRosterChanged() }
        case .transferAccept, .transferReject, .transferReady, .transferCommitted, .transferChunkAck:
            // Session-transfer replies (mesh P5) only reach a *source* Mac; a phone is never one.
            break
        case .transcriptChunk(let chunk):
            // A slice of a *background prefetch*: accumulate it whole — it never touches the
            // open transcript's cursor/dedup state, which belongs to the on-screen session.
            if chunk.requestID == prefetchRequestID {
                if chunk.sessionID == prefetchSessionID { prefetchEvents.append(contentsOf: chunk.events) }
                break
            }
            // One ordered slice of the full-history fetch we started on open. Match on request id so
            // a stale batch from a previous open (session switched underneath us) is ignored.
            guard chunk.requestID == transcriptFetchRequestID, chunk.sessionID == openSessionID else { break }
            // De-dup against the tail/live stream and advance the warm-resubscribe cursor exactly like
            // a snapshot/events batch, then hand the fresh (older) events to RemoteStore, which merges
            // them into the transcript by seq rather than appending.
            let fresh = chunk.events.filter { !seenSeq.contains($0.seq) }
            seenSeq.formUnion(chunk.events.map(\.seq))
            if let maxSeq = chunk.events.map(\.seq).max() { openMaxSeq = max(openMaxSeq ?? 0, maxSeq) }
            if !fresh.isEmpty { callbacks.openBackfill(EventBatch(sessionID: chunk.sessionID, events: fresh)) }
        case .transcriptFetchComplete(let done):
            if done.requestID == prefetchRequestID { finishPrefetch(delivering: true); break }
            // Terminal success — every batch shipped. Clear the in-flight id; the cursor/dedup state
            // is already advanced by the chunks above.
            if done.requestID == transcriptFetchRequestID { transcriptFetchRequestID = nil }
        case .transcriptUnavailable(let un):
            if un.requestID == prefetchRequestID { finishPrefetch(delivering: false); break }
            // The host holds no transcript for this session (or can't serve the format). The cold tail
            // still shows; there's just no deeper history to add. Clear the in-flight id.
            if un.requestID == transcriptFetchRequestID { transcriptFetchRequestID = nil }
        case .toolSummaries:
            // Collapsed Bash summary lines the owner pushes to peer *Macs* (mesh session sync).
            // The phone renders its own deterministic command summaries, so it ignores these.
            break
        case .hydrangeaHeads, .hydrangeaHeadAdvanced, .hydrangeaStorageChanged,
            .hydrangeaManifestData, .hydrangeaManifestUnavailable,
            .hydrangeaShardData, .hydrangeaShardUnavailable:
            // Hydrangea shard replication (docs/HYDRANGEA_SHARDING.md §8.6, D13): phones hold no
            // Hydrangea store, no key custody, and never mirror — every case is inert here. The
            // phone never sends the fetch verbs (it doesn't advertise `canMirrorHydrangea`), so
            // these arrive only if a future host misroutes; ignoring them is the contract.
            break
        case .hydrangeaLockDecision, .hydrangeaLockTryDecision, .hydrangeaLockLedgerAdvanced:
            // Hydrangea lock verbs (HYDRANGEA_SHARDING §17.5): phones never acquire and hold no
            // ledger fold — the lock viewer rides the sync-protocol snapshots. Inert (D13).
            break
        case .transcriptReverted(let reverted):
            // The owner reverted/undid this chat — the transcript was truncated to `throughSeq`.
            // Tell RemoteStore first (it records the applied revert epoch so the summary-level
            // missed-revert heal knows this device converged via this precise path).
            callbacks.transcriptReverted(reverted)
            if reverted.sessionID == openSessionID {
                // On screen: drop our cursor/dedup state for the dropped seqs (so a warm-resubscribe
                // replays from the new tip, not the stale one) and have RemoteStore shrink the live
                // transcript + rewrite its cache to match.
                seenSeq = seenSeq.filter { $0 <= reverted.throughSeq }
                openMaxSeq = reverted.throughSeq == 0 ? nil : reverted.throughSeq
                callbacks.openReverted(reverted.sessionID, reverted.throughSeq)
            } else {
                // Not on screen: nothing live to shrink, but truncate the offline cache so a later
                // open doesn't re-seed the dropped tail via the grow-only seed merge.
                SessionCache.truncateEvents(for: reverted.sessionID, throughSeq: reverted.throughSeq)
            }
        case .relayMembership(let membership):
            // The host issued/refreshed this device's relay credential (mesh P2). Persist it
            // in place (no reordering — this can arrive from a non-active Mac) so the relay
            // is a dial candidate on the next reconnect; also patch the in-memory pin so an
            // imminent retry uses the fresh token without a registry round-trip.
            IdentityStore.updatePairedHost(id: hostID) {
                $0.relayRoomID = membership.roomID
                $0.relayMembershipToken = membership.token
                $0.relayURL = membership.url
            }
            if pinnedHost?.fingerprint == hostID {
                pinnedHost?.relayRoomID = membership.roomID
                pinnedHost?.relayMembershipToken = membership.token
                pinnedHost?.relayURL = membership.url
            }
            // A fresh membership can name a new room, which the cached connection token (minted
            // against the old one) wouldn't admit us to — drop it so the next dial re-mints.
            relayConnectionToken = nil
        case .pairingCode(let qr):
            // This Mac minted a join code we asked for ("add a device to this mesh") — hand it up
            // to RemoteStore for the QR/copy sheet.
            callbacks.pairingCodeReceived(qr)
        case .macPairRequested(let req):
            // A Mac is joining via a code we shared and needs allow/deny — forward it up so the
            // phone can approve this exact request ID.
            callbacks.macPairRequested(req)
        case .macPairResolved(let deviceID, _):
            // Answered on this Mac or another device (or timed out) — dismiss the prompt.
            callbacks.macPairResolved(deviceID)
        case .projectCreated(let outcome):
            // The host settled a createProject we sent — hand it up so the Add Project sheet
            // resolves (success or failure). Correlation by requestID happens in RemoteStore.
            callbacks.projectCreated(outcome)
        case .intelligenceRequest(let request):
            // A runner host delegated one AFM job here (docs/HYDRANGEA_RUNNER.md §5) — it only
            // ever sends these after this app advertised `canProvideIntelligence`. Generate off
            // the event stream (a model call takes seconds) and answer with the same id.
            Task { [weak self] in
                let result = await PhoneIntelligenceExecutor.execute(request)
                self?.send(.intelligenceResult(result))
            }
        case .chatStarted(let outcome):
            // Mesh-dispatch ack — up to RemoteStore's requestID correlation map (the "Auto
            // (Mesh)" composer destination awaits it).
            callbacks.chatStarted(outcome)
        case .casts(let batch):
            // Live mesh casts — up to the merged ledger (identity dedup across N connections).
            callbacks.castsReceived(batch.casts)
        case .castCatchUp(let catchUp):
            // One catch-up batch for one (origin, channel) — `reset` handling lives in the ledger.
            callbacks.castCatchUp(catchUp)
        case .settings(let settings):
            // The account-level synced settings changed on the host — adopt the new truth.
            callbacks.settingsChanged(settings)
        case .intelligenceCatalog(let catalog):
            // The host re-resolved its routes (a provider came or went, a quota window moved) —
            // the rail's preview follows, so it never names a model this Mac can't reach.
            intelligenceCatalog = catalog
            callbacks.didUpdate()
        case .intelligencePreview(let preview):
            callbacks.intelligencePreview(preview)
        case .agentLoginChallenge(let challenge):
            // Remote agent sign-in: the host built the consent URL for an attempt this phone
            // began — up to RemoteStore's flow (browser + redirect capture).
            callbacks.agentLoginChallenge(challenge)
        case .agentLoginResult(let result):
            callbacks.agentLoginResult(result)
        case .agentAuthStatus(let statuses):
            // Per-provider install/auth state (pushed post-hello and on change) — feeds the
            // Agent Accounts list and the in-chat sign-in affordance.
            let isSnapshot = !didReceiveAgentAuthSnapshot
            didReceiveAgentAuthSnapshot = true
            agentAuthStatuses = statuses
            callbacks.didUpdate()
            // The host only re-pushes this after a credential moved (a sign-in here or on any
            // other device, a mirrored login, a key entry, a revocation), so a *non-snapshot*
            // push naming an authenticated provider is this phone's one observable "the login
            // you were nagged about happened" signal. It has to be the transition, not the flag:
            // an expired-but-present credential still reads as authenticated.
            if !isSnapshot {
                let refreshed = statuses.filter(\.authenticated).map(\.provider)
                if !refreshed.isEmpty { callbacks.agentAuthRefreshed(refreshed) }
            }
        case .appEvent:
            break // Phase 1 placeholder
        case .directAnswer(let offer):
            directBox?.deliver(.answer(offer))
        case .directGo:
            directBox?.deliver(.go)
        case .directDecline(let reason):
            directBox?.deliver(.decline(reason))
        case .credentialNeeded(let need):
            // The host's sealing key rides this push (kinds may be empty — a cockpit Mac never
            // asks, a runner lists what it's missing). The key is what the one-shot API-key
            // flow seals to (REMOTE_AGENT_LOGIN §8) — cache it either way. Non-empty kinds
            // are a real ask: answer from the phone vault, sealing ONLY requested kinds
            // (empty kinds must solicit nothing — that contract is load-bearing for the
            // cockpit Mac's key-advertisement push).
            credentialSealingKey = need.sealingPublicKey.isEmpty ? nil : need.sealingPublicKey
            callbacks.didUpdate()
            if !need.kinds.isEmpty, capabilities.canReceiveSealedCredentials {
                Task { [weak self] in
                    guard let envelope = await PhoneCredentialVault.shared.sealedEnvelope(for: need)
                    else { return }
                    self?.send(.credentialProvision(envelope))
                }
            }
        case .credentialUpdate(let envelope):
            // A host rotated a credential and mirrored it here, sealed to this phone's vault
            // key — land it newest-wins (the shared comparators), then re-gossip the manifest
            // so the host's descriptor view tracks the fresh stamp.
            Task { [weak self] in
                let landed = await PhoneCredentialVault.shared.land(envelope)
                guard !landed.isEmpty, let self else { return }
                self.gossipCredentialManifest()
                self.callbacks.credentialsChanged()
            }
        case .credentialRevoked(let tombstones):
            // A credential kind was deleted mesh-wide — clear the phone vault's copy and
            // record the stones so this phone's own manifest stops offering it. No re-send:
            // the host that pushed this owns the fan-out; a replay no-ops in the vault.
            Task { [weak self] in
                let applied = await PhoneCredentialVault.shared.applyTombstones(tombstones)
                guard !applied.isEmpty, let self else { return }
                self.gossipCredentialManifest()
                self.callbacks.credentialsChanged()
            }
        case .runnerPoolCredential:
            // The owner's runner-pool credential (item 4) — inert until the phone grows a
            // pool-management surface; Macs are the managers today.
            break
        case .wireError(let error):
            if error.code == .channelMismatch {
                connectivity = .failed(error.message)
                callbacks.didUpdate()
                break
            }
            guard error.code != .alreadyResolved else { break }
            // A sealed refusal while pairing is the Mac's answer (a decline, or the Mac's own
            // 120 s limit running out) or "busy" — not a reason to ask the Mac again on the next
            // transport. End the attempt with one message; `.closed` then dials nothing more.
            // Matches the code only, never the message text.
            if connectPlan?.pairingPayload != nil,
               error.code == .unauthorized || error.code == .pairingBusy {
                let text = error.code == .pairingBusy
                    ? "\(hostName) is answering another pairing request. Try again in a moment."
                    : "\(hostName) didn't approve this iPhone: it was declined, or not answered within two minutes. Scan the code again to try again."
                pairingAnswerTask?.cancel(); pairingAnswerTask = nil
                isAwaitingPairingAnswer = false
                lanConnectTimeout?.cancel(); lanConnectTimeout = nil
                connectPlan = nil
                connectivity = .failed(text)
                callbacks.pairingStateChanged(.ended(text))
                callbacks.didUpdate()
                break
            }
            guard connectPlan == nil else { break }
            callbacks.wireError(error)
        case .failed(let message):
            if tryNextCandidate() { break }
            // A failure while the phone waited on the Mac's user ends the wait now, with the same
            // message a dropped connection gets, instead of leaving "Waiting" up until a close
            // (or the 130 s bound) follows.
            endPairingWaitWithoutAnswer()
            connectPlan = nil
            if case .failed = connectivity {} else { connectivity = .failed(message) }
            callbacks.didUpdate()
            scheduleRetry(host: pinnedHost)
        case .closed:
            if !connectivity.isLive, tryNextCandidate() { break }
            endPairingWaitWithoutAnswer()
            if connectivity.isLive {
                connectivity = .reconnecting
            } else if connectPlan?.pairingPayload != nil {
                if case .failed = connectivity {} else {
                    connectivity = .failed("Couldn't connect to your Mac — check that it's reachable, then scan again.")
                }
            } else if case .failed = connectivity {
                // keep the surfaced error
            } else {
                // Reconnect-mode chain exhausted through channel closes (the LAN/relay connect
                // watchdogs surface that way) — mirror `asyncAttemptFailed` so the row reads
                // "host offline" through the retry backoff instead of a stale "Connecting…".
                connectivity = .hostOffline
            }
            connectPlan = nil
            callbacks.didUpdate()
            scheduleRetry(host: pinnedHost)
        }
    }

    // MARK: - Hydrangea direct upgrade (SYNC §3.3)

    /// Once a relay session is live, arm its mux and start the background hole-punch upgrade.
    /// The relay stays the session's spine; a successful punch just moves the frames off it.
    /// `onPathChanged` flips the "Connected · Direct" chip (and back on failback). No-op unless
    /// this is a relay session, both ends advertise the capability, and the kill switch is off.
    private func startDirectUpgradeIfPossible(welcome: Welcome) async {
        guard directEnabled, activeTransport == .relay, directTask == nil,
              let mux = directMux, welcome.capabilities.canDirectConnect,
              let hash = await client?.handshakeHash()
        else { return }
        mux.arm(bindingKey: MultipathFrameChannel.bindingKey(handshakeHash: hash))
        mux.onPathChanged = { [weak self] hint in
            Task { @MainActor in self?.directPathChanged(hint) }
        }
        let box = DirectReplyBox()
        directBox = box
        let trigger = DirectUpgradeTrigger()
        directTrigger = trigger
        let client = self.client
        // Session-long: retries on a backoff while the session stays on the relay, and again
        // after a failback from direct (bridged-direct plan D2).
        directTask = Task { [weak self, box, mux, client, trigger] in
            await DirectUpgradeDriver.runForSession(
                mux: mux, replies: box, trigger: trigger,
                send: { msg in await client?.send(msg) },
                fallback: { [weak self] attempt in
                    await self?.attemptBridge(mux: mux, attempt: attempt)
                },
                onOutcome: { [weak self] outcome in
                    Task { @MainActor in self?.noteDirectOutcome(outcome) }
                })
        }
    }

    private func noteDirectOutcome(_ outcome: DirectAttemptOutcome) {
        let host = String(hostID.prefix(8))
        directLog.notice("direct attempt peer=\(host, privacy: .public) \(outcome.logFields, privacy: .public)")
        guard connectivity.isLive else { return }
        directOutcome = outcome
        callbacks.didUpdate()
    }

    /// Keep the authenticated Relay session available while checking the cheapest path. A proven
    /// LAN endpoint gets one LAN-first reconnect; otherwise STUN begins. Failure at either stage
    /// leaves or returns the connection on Relay.
    private func optimizeRelayConnection(welcome: Welcome, client: SyncClient) {
        guard self.client === client else { return }
        if skipNextLANOptimization {
            skipNextLANOptimization = false
            Task { [weak self] in await self?.startDirectUpgradeIfPossible(welcome: welcome) }
            return
        }
        guard let host = pinnedHost, pathMonitor.canUseLAN,
              let endpoint = discovery.endpoint(
                forFingerprint: host.fingerprint, lanHost: host.lanHost, lanPort: host.lanPort)
        else {
            Task { [weak self] in await self?.startDirectUpgradeIfPossible(welcome: welcome) }
            return
        }
        lanUpgradeProbe?.cancel()
        lanUpgradeProbe = Task { [weak self, weak client] in
            let reachable = await Self.probeReachable(endpoint)
            guard let self else { return }
            self.lanUpgradeProbe = nil
            guard !Task.isCancelled, let client, self.client === client,
                  self.connectivity.isLive, self.activeTransport == .relay
            else { return }
            if reachable, let host = self.pinnedHost {
                self.skipNextLANOptimization = true
                self.reconnectAttempts = 0
                self.reconnect(to: host, preferLAN: true)
            } else {
                await self.startDirectUpgradeIfPossible(welcome: welcome)
            }
        }
    }

    /// The live data path migrated (direct upgrade / failback). Reflect it in the status chip
    /// without disturbing the relay-backed session underneath.
    private func directPathChanged(_ hint: SyncTransportHint) {
        guard connectivity.isLive else { return }
        activeTransport = hint
        connectivity = .connected(hint)
        callbacks.didUpdate()
    }

    private func teardownDirect() {
        directTask?.cancel(); directTask = nil
        directBox?.finish(); directBox = nil
        directTrigger = nil
        directMux = nil
        directOutcome = nil
        // Streams through this host die with the connection; a mux they rode fails back.
        if let table = bridgeTable { Task { await table.connectionEnded() } }
        bridgeOfferBox?.finish()
        bridgeTable = nil
        bridgeOfferBox = nil
    }

    // MARK: - Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3)

    /// Route this connection's bridge messages when the host bridges: stream events to the table
    /// (this host as the bridge), offer replies to the box (this host as the target).
    private func installBridge(welcome: Welcome) async {
        guard BridgePathSetting.enabled(), welcome.capabilities.canBridge, let client else { return }
        let table = BridgeStreamTable(bridgeDeviceID: welcome.host.hostID) { [weak client] msg in
            await client?.send(msg)
        }
        let box = BridgeOfferReplyBox()
        bridgeTable = table
        bridgeOfferBox = box
        await client.setBridgeSink { event in
            if case .offerReply(let reply) = event {
                box.deliver(reply)
            } else {
                await table.handle(event)
            }
        }
        // A link that does not ride the relay can bridge for this phone's other relay sessions.
        if activeTransport != .relay { callbacks.bridgeCandidateChanged() }
    }

    /// Send one bridge verb on this connection (as the target of an offer).
    func sendBridge(_ msg: ClientMsg) async {
        await client?.send(msg)
    }

    /// Cut the direct driver's backoff short (a bridge candidate appeared).
    func pokeDirectUpgrade() {
        directTrigger?.poke()
    }

    private func attemptBridge(mux: MultipathFrameChannel, attempt: Int) async -> DirectAttemptOutcome? {
        guard let bridgeFallback else { return nil }
        return await bridgeFallback(self, mux, attempt)
    }

    // MARK: - Send / retry / teardown

    func send(_ msg: ClientMsg) {
        guard let client else { return }
        Task { await client.send(msg) }
    }

    /// `send`, for an intent the user is waiting on: says whether the message went out. No client
    /// (never connected, or torn down) is `.noSession`; the SDK adds `.refused` for a message that
    /// cannot be encoded, and `.noSession` again once the connection has closed.
    func deliver(_ msg: ClientMsg) async -> SyncClient.SendResult {
        guard let client else { return .noSession }
        return await client.send(msg)
    }

    /// Whether this host serves `panel` as a live view in a schema this build reads: the Welcome
    /// negotiated live views *and* its facet names the panel.
    func servesLiveView(_ panel: KeyPath<NucleicViewsFacet, Int?>) -> Bool {
        capabilities.canServeLiveViews
            && NucleicViewsFacet(facets: hostFacets)?.serves(panel) == true
    }

    /// Open a live view on this host over the current connection. A reconnect ends the view
    /// (its frames finish with `LiveViewTerminated(reason: nil)`); the caller reopens with its
    /// resume point, which lands on whichever client is current then.
    func openLiveView(
        namespace: String, sessionID: SessionID?, params: JSONValue, resume: LiveViewResume?
    ) async throws -> LiveView {
        guard let client else {
            throw WireError(code: .unsupported, message: "not connected")
        }
        return try await client.openView(
            namespace: namespace, sessionID: sessionID, params: params, resume: resume)
    }

    /// Echo the exact request ID supplied by the host. Requests decoded from an older Mac carry
    /// nil; sending that nil remains wire-compatible, and a current Mac deliberately fails it closed.
    func respondToMacPairing(_ request: WireMacPairRequest, approved: Bool) {
        send(.respondMacPair(
            request.deviceID, approved, requestID: request.requestID))
    }

    /// Push this phone's credential manifest at the host (phone as credential HOLDER):
    /// descriptors + tombstones + the vault's sealing key, never secret bytes. Only ever sent
    /// to a host that advertised `canReceiveSealedCredentials` (callers gate; an older host
    /// throws on the unknown tag). Vault reads run on the vault actor — off the main actor.
    func gossipCredentialManifest() {
        guard capabilities.canReceiveSealedCredentials else { return }
        Task { [weak self] in
            let manifest = await PhoneCredentialVault.shared.manifest(
                deviceID: IdentityStore.deviceID())
            self?.send(.credentialManifest(manifest))
        }
    }

    /// Pull the open session's *full* transcript via mesh full-transcript sync and merge it into the
    /// transcript on screen. The cold `subscribe` only returns the host's 200-event tail, so without
    /// this the phone shows nothing from before it connected. `afterSeq: 0` asks for the whole history
    /// (overlap with the tail is deduped on arrival). Idempotent per open — guarded by
    /// `didStartFullFetch` — and a no-op when the host predates `canSyncTranscripts` (the tail still
    /// shows) or the connection isn't live yet (the reconnect handler retries once it is).
    func fetchFullTranscript(_ sessionID: SessionID) {
        guard sessionID == openSessionID, !didStartFullFetch,
              capabilities.canSyncTranscripts, client != nil else { return }
        didStartFullFetch = true
        let requestID = UUID().uuidString
        transcriptFetchRequestID = requestID
        send(.fetchTranscript(TranscriptFetch(requestID: requestID, sessionID: sessionID, afterSeq: 0)))
    }

    /// Whether a background transcript prefetch can start now: live, the host can serve
    /// transcript fetches, and no prefetch is already in flight (they run one at a time).
    var canPrefetchTranscript: Bool {
        connectivity.isLive && capabilities.canSyncTranscripts && client != nil && prefetchRequestID == nil
    }

    /// Fetch a session's transcript in the background — no subscribe, no open — so the offline
    /// cache is warm before the user ever opens the session. `afterSeq` bounds the pull to what
    /// the cache is missing. The result (all chunks, merged) arrives via
    /// `callbacks.transcriptPrefetched`; returns false when it can't start (caller retries on a
    /// later session-list update).
    @discardableResult
    func prefetchTranscript(_ sessionID: SessionID, afterSeq: UInt64) -> Bool {
        guard canPrefetchTranscript else { return false }
        let requestID = UUID().uuidString
        prefetchRequestID = requestID
        prefetchSessionID = sessionID
        prefetchEvents = []
        send(.fetchTranscript(TranscriptFetch(requestID: requestID, sessionID: sessionID, afterSeq: afterSeq)))
        return true
    }

    /// Settle the in-flight prefetch: hand what arrived to RemoteStore (nothing on
    /// unavailable/disconnect) and clear the slot so the next queued prefetch can start.
    private func finishPrefetch(delivering: Bool) {
        guard let sessionID = prefetchSessionID else { return }
        let events = delivering ? prefetchEvents : []
        prefetchRequestID = nil
        prefetchSessionID = nil
        prefetchEvents = []
        callbacks.transcriptPrefetched(sessionID, events)
    }

    /// The device's network path changed (Wi-Fi ⇄ cellular, joined/left a network). React now rather
    /// than waiting for a zombie LAN socket to time out or the reconnect backoff to elapse — this is
    /// what makes the transport switch feel immediate. Only reconnect-managed hosts (a pinned host)
    /// re-plan here; a host mid-pairing runs its own one-shot candidate chain.
    func networkPathChanged() {
        guard let host = pinnedHost else { return }
        // Using (or dialing) LAN but LAN is no longer reachable → the socket is dead in all but name.
        // Drop it and re-plan now; `buildCandidates` skips LAN and dials tailnet/relay.
        if activeTransport == .lan, !pathMonitor.canUseLAN {
            reconnectAttempts = 0
            reconnect(to: host)
            return
        }
        // Offline/reconnecting and the network just came back or changed → retry immediately instead
        // of sitting out the remaining backoff.
        if !connectivity.isLive, pathMonitor.isSatisfied {
            reconnectAttempts = 0
            reconnect(to: host)
            return
        }
        // Live over a fallback transport (tailnet/relay) and the path just changed. On cellular this
        // is a tower roam that may have rebound our IP and silently killed the WebSocket — the tunnel
        // does NOT reliably survive an IP rebind, contrary to the interface-swap case. Don't trust the
        // stale `.connected`: fast-probe it and re-dial the instant it fails to answer (sub-second),
        // rather than waiting out the 25s relay ping / 55s keepalive / URLSession's own detection.
        // `revalidate` also runs `maybeUpgradeToLAN`, so the LAN return leg (rejoined the Mac's Wi-Fi)
        // is still covered here.
        if connectivity.isLive, activeTransport != .lan {
            // A new network may punch where the old one could not: cut the direct driver's
            // backoff short (a no-op unless this session is on the relay).
            directTrigger?.poke()
            revalidate()
            return
        }
        // Live over LAN (or a path change with nothing to re-probe) → just try the LAN return leg.
        maybeUpgradeToLAN()
    }

    /// Probe whether the pinned Mac is reachable over LAN right now and, if so, switch back to the
    /// direct connection — the tailnet/relay → LAN return leg. Only meaningful while live over a
    /// non-LAN transport with a LAN-capable path available; a bare TCP connect to the pinned LAN
    /// endpoint that reaches `.ready` is the "the Mac is on this network" signal. The probe runs
    /// entirely off the live connection, so joining a *foreign* Wi-Fi (no Mac here) costs one short,
    /// silent connect attempt and leaves the working tunnel untouched.
    private func maybeUpgradeToLAN() {
        guard let host = pinnedHost, connectivity.isLive, activeTransport != .lan,
              pathMonitor.canUseLAN, lanUpgradeProbe == nil,
              let endpoint = discovery.endpoint(
                forFingerprint: host.fingerprint, lanHost: host.lanHost, lanPort: host.lanPort)
        else { return }
        lanUpgradeProbe = Task { [weak self] in
            let reachable = await Self.probeReachable(endpoint)
            guard let self else { return }
            self.lanUpgradeProbe = nil
            // Re-check the world didn't move under us during the probe (still live, still not on LAN,
            // LAN still available) before tearing a working connection down.
            guard !Task.isCancelled, reachable, self.connectivity.isLive,
                  self.activeTransport != .lan, self.pathMonitor.canUseLAN,
                  let host = self.pinnedHost
            else { return }
            self.reconnectAttempts = 0
            self.skipNextLANOptimization = true
            self.reconnect(to: host, preferLAN: true)
        }
    }

    /// Bare TCP reachability check for `maybeUpgradeToLAN`: does `endpoint` accept a connection within
    /// `timeoutSeconds`? Tears the probe socket down regardless — it only tests reachability, never
    /// carries traffic. A short timeout so a foreign Wi-Fi (Mac absent) doesn't stall the check.
    private static func probeReachable(_ endpoint: NWEndpoint, timeoutSeconds: Double = 3) async -> Bool {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "nucleic.remote.lanprobe")
        let once = ProbeOnce()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.take() { cont.resume(returning: true) }
                        connection.cancel()
                    case .failed, .cancelled:
                        if once.take() { cont.resume(returning: false) }
                    default:
                        break
                    }
                }
                queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                    if once.take() { cont.resume(returning: false) }
                    connection.cancel()
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Foreground liveness check — the fast-reconnect path. iOS suspends the app when it's
    /// backgrounded, which silently kills the socket; but no `.closed`/`.failed` reaches us while
    /// we're frozen, so this connection can wake still marked `.connected`. Trusting that stale
    /// state means nothing reconnects until the 55s keepalive deadline (or ~15s TCP keepalive)
    /// finally notices — the several-second (or worse) stall on return. Instead: if we're already
    /// not live, re-dial now with no backoff; if we *look* live, actively ping and re-dial the
    /// instant the link fails to answer within a tight deadline. A pinned host only (a host
    /// mid-pairing runs its own one-shot chain and has no `pinnedHost`).
    func revalidate() {
        guard let host = pinnedHost else { return }
        guard connectivity.isLive, let client else {
            reconnectAttempts = 0
            reconnect(to: host)
            return
        }
        // Already live — but if we're on a fallback transport and a LAN path exists now, try to move
        // back to the direct connection (foregrounding on the Mac's Wi-Fi after being away on cellular,
        // where no path-change event fired while suspended).
        maybeUpgradeToLAN()
        revalidateTask?.cancel()
        revalidateTask = Task { [weak self] in
            // A generous bound on a pong round-trip (LAN <10ms, relay <200ms) — only paid in full
            // when the link is actually dead; a live one answers and exits in ~1 RTT. Kept well
            // under the follow-on re-dial so the whole dead-link reconnect stays sub-second.
            let alive = await client.probeAlive(within: .milliseconds(600))
            guard !Task.isCancelled, let self, self.client === client,
                  self.connectivity.isLive else { return }
            if !alive {
                self.reconnectAttempts = 0
                self.reconnect(to: host)
            }
        }
    }

    private func scheduleRetry(host: PairedHost?) {
        guard let host else { return }
        reconnectAttempts += 1
        let delay = min(Double(reconnectAttempts) * 1.5, 10)
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.connectivity.isLive else { return }
            self.reconnect(to: host)
        }
    }

    func teardown() {
        retryTask?.cancel(); retryTask = nil
        revalidateTask?.cancel(); revalidateTask = nil
        connectTask?.cancel(); connectTask = nil
        lanUpgradeProbe?.cancel(); lanUpgradeProbe = nil
        connectPlan = nil
        teardownClient()
    }

    private func teardownClient() {
        lanConnectTimeout?.cancel(); lanConnectTimeout = nil
        pairingAnswerTask?.cancel(); pairingAnswerTask = nil
        // A teardown (Cancel, a new scan, a reconnect pass dropping an unpaired host) while the
        // phone waited on the Mac: clear the store's waiting state, there is no attempt left.
        if isAwaitingPairingAnswer {
            isAwaitingPairingAnswer = false
            callbacks.pairingStateChanged(nil)
        }
        eventTask?.cancel(); eventTask = nil
        teardownDirect()
        if let client { Task { await client.disconnect() } }
        client = nil
        // The next connection opens with its own post-hello auth snapshot — arm the latch so that
        // one isn't read as a credential change.
        didReceiveAgentAuthSnapshot = false
        // A dropped connection loses the in-flight prefetch's remaining chunks — settle it empty
        // so RemoteStore's queue isn't left waiting on a completion that will never arrive.
        finishPrefetch(delivering: false)
    }

    #if DEBUG || NUCLEIC_STRESS_HARNESS
    // MARK: - Stress harness hook (DemoStress.swift; never compiled into a shipping build)

    /// Present this connection as a live, fully capable host with no socket behind it, so the
    /// stress harness can drive the real receive path below. `send` stays a no-op (no client).
    func stressMarkLive() {
        connectivity = .connected(.lan)
        grantedScope = .control
        callbacks.didUpdate()
    }

    /// Feed one host event through the same `handle` a live `SyncClient` stream does: the seq
    /// dedup, this host's session list, and every callback into `RemoteStore`.
    func stressInject(_ event: SyncClient.Event) async {
        await handle(event, pairingPayload: nil)
    }
    #endif
}

/// Where a pairing attempt stands once the Mac has been reached (T3 tenancy: a new device waits for
/// the user's answer on the Mac). `RemoteStore.pairingAttempt` carries it to the views; nil means
/// nothing to show — no attempt, one still connecting, or one that succeeded.
enum PairingAttemptState: Equatable {
    /// The handshake completed: the Mac is there and is waiting for its user to answer.
    case awaitingAnswer(hostName: String)
    /// The attempt ended without pairing; the associated text tells the user what to do next.
    case ended(String)
}

/// A thread-safe "fire once" latch: the `NWConnection` reachability probe resolves its continuation
/// from a state callback *or* a timeout, on the same queue but from different closures — `take()`
/// returns true to exactly one caller so the continuation is resumed exactly once.
private final class ProbeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
