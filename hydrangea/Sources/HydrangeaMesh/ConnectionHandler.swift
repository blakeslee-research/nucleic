import Foundation
import HydrangeaProtocol
// The portable `Logger` stand-in on platforms without `os`.
import HydrangeaCore

#if canImport(os)
import os
#endif

/// Outbound backpressure decisions: one line when a connection's bulk streams pause or resume,
/// and one when it is closed as a slow consumer (sizes and message kinds, never payloads).
private let backlogLog = Logger(subsystem: "com.nucleic", category: "mesh-backpressure")

/// Drives one client connection: routes + runs the Noise handshake, authenticates the
/// device, exchanges hello/welcome, then services `ClientMsg`s and pushes filtered
/// `HostBroadcast`s. One actor per connection — all sealing/sending is actor-isolated, so
/// the Noise nonce order matches the wire order.
actor ConnectionHandler {
    let id = UUID()
    private let connection: any FrameChannel
    /// Which transport this connection arrived on, when the channel self-identifies (LAN/tailnet/
    /// relay). `nonisolated` + immutable so `SyncHost` can read it on unregister without hopping the
    /// actor — it drives the "a LAN link just dropped, nudge the device onto a non-local path" push.
    nonisolated let transport: SyncTransportHint?
    private let bridge: any SyncHostBridge
    private let identity: DeviceIdentity
    private let store: any PairedDeviceStore
    private weak var host: SyncHost?

    private var session: SecureSession?
    private var protocolVersion = SyncProtocol.legacyVersion
    private var wireDialect: HydrangeaWireDialect = .v1
    private var deviceID = ""
    private var deviceName = ""
    private var grantedScope: DeviceScope = .approve
    /// What kind of device the authenticated peer is (mesh P4/P5). Recorded at hello so the
    /// session-transfer verbs can be gated to mac peers only — a phone must never drive a transfer.
    private var peerKind: PeerKind = .iphone
    /// Whether the authenticated peer advertised `WireClientCapabilities.canSyncRoster` (mesh
    /// "join"). Gates pushing `HostMsg.meshRoster` to it — an older client that never advertised
    /// it stays on the display-only `listPeers` path and would `.unknown`-drop a roster push.
    private var clientSyncsRoster = false
    /// Whether the authenticated peer advertised `WireClientCapabilities.canHoldGuests` (tenancy
    /// plan §3.5.7). False ⇒ every roster pushed to it has its guest members removed
    /// (`MeshRosterFilter`).
    private var clientHoldsGuests = false
    /// Whether the authenticated peer advertised `WireClientCapabilities.canEnforceGuests` (T3, owner decision s). False ⇒
    /// no roster and no peer list sent to it names a guest (`MeshRosterFilter`, G5; `listPeers`, G12): a build that
    /// holds guests without enforcing them (1042) must never learn one and serve it as a member.
    private var clientEnforcesGuests = false
    /// Whether the authenticated peer advertised `WireClientCapabilities.canHoldVaultEntries` on this connection's `Hello`
    /// (credential vault plan §6.1). False ⇒ no `vault-entry/` record, need kind or tombstone and no `vault.audit` cast is
    /// sent to it, whichever path builds the message.
    private var clientHoldsVaultEntries = false
    /// Whether this connection's pin is a guest (tenancy plan §7.1). Read from the pin at hello, never from the declared
    /// kind; every inbound verb and outbound push for a guest goes through the guest verdicts below.
    private var peerIsGuest = false
    /// The guest's grant as its `Welcome` carried it; nil for a member.
    private var peerGrant: GuestGrant?
    /// The grant revision the `Welcome` carried; nil for a member (r0 in G3). `reauthorize()` closes the connection when
    /// the pin's revision differs, so a guest learns a revised grant only from its next `Welcome`.
    private var welcomedGrantRevision: UInt64?
    /// G2: refusals per verb on this connection; the first of each is logged at once, the rest at close.
    private var guestRefusalCounts: [String: Int] = [:]
    /// G12 is logged once per connection.
    private var loggedPeerListWithheld = false
    /// T3-12: set while `helloWelcome` awaits the answer to a pairing ask. The joiner sends nothing between its `Hello`
    /// and the `Welcome`, so the liveness watchdog skips the connection meanwhile; the bridge's deadline bounds the wait,
    /// and `pairingAnswerCap` bounds it here whatever the bridge does.
    private var awaitingPairingAnswer = false
    /// Whether this connection authenticated with the pairing code (`HandshakePreamble.mode == .pair`), as opposed to
    /// a reconnect. T3-13: a held device that pairs this way is asked about like a new device (`helloWelcome`).
    private var pairingHandshake = false
    /// The pairing secret this connection's handshake proved knowledge of, set only when it was the host's marked
    /// local-renderer secret (`SyncHost.beginPairing(localRenderer: true)`) and the peer's address is a loopback one.
    /// Decided from the handshake (the secret the responder keyed Noise with), never from anything the joiner declares.
    /// `helloWelcome` still asks the host whether that secret is live before it relies on it.
    private var localRendererPSK: Data?
    /// T3 (finding 5): the longest `helloWelcome` waits for the answer to a pairing ask before it reads as declined. A
    /// little above the node's own 120 s deadline on the ask, so a node always answers first; an embedder whose
    /// `decideInboundPairing` never answers cannot hold the connection open for ever.
    private let pairingAnswerCap: Duration
    /// T3 (finding 4): the guest's view of this host's own sessions, so a broadcast to a guest holding `mesh.view` asks
    /// the bridge for nothing. Session ID to project ID for every own session this guest may see, rebuilt from the
    /// host's own list whenever a filtered `sessionList` is built for this connection (a reply, a fan-out copy, an owed
    /// re-read, a refresh) and kept current by `sessionUpdated`. A session that is in neither this map nor
    /// `guestHiddenSessionIDs` has unknown visibility and is never sent until a refresh (`refreshGuestVisibility`)
    /// finds it in the host's own list and granted.
    private var guestVisibleSessions: [SessionID: String] = [:]
    /// Sessions a rebuild or refresh found not visible to this guest (not in the host's own list, a mirror or a
    /// Scratch chat, say, or in a project its grant does not name). Their updates schedule no refresh until the next
    /// rebuild or a change of the project keys clears this.
    private var guestHiddenSessionIDs: Set<SessionID> = []
    /// `bridge.guestProjectKeys()` as last fetched for this connection: fetched at most once per broadcast, and again
    /// only after `noteGuestProjectSet` sees the dashboard's project set change. The grant needs no invalidation here:
    /// a revised grant closes the connection (`reauthorize`).
    private var guestProjectKeysCache: [GuestProjectKey]?
    /// The project IDs of the last dashboard this guest connection saw, the signal that the host's projects changed.
    private var guestDashboardProjectIDs: Set<String>?
    /// The coalesced background refresh of `guestVisibleSessions`, off the fan-out path; at most one at a time.
    private var guestVisibilityRefreshTask: Task<Void, Never>?
    private var guestVisibilityRefreshAgain = false
    /// The sessions of unknown visibility a refresh was scheduled for. One the refresh does not find visible (not in
    /// the host's own list, or not granted) joins `guestHiddenSessionIDs`, so its later updates cost nothing.
    private var guestVisibilityLookups: Set<SessionID> = []
    /// T4: the coalesced resend of the guest's filtered `sessionList` (`scheduleGuestSessionListResend`): at most one task,
    /// and whether another pass is owed.
    private var guestListResendTask: Task<Void, Never>?
    private var guestListResendAgain = false
    /// T4: the sessions dropped from this guest's view since the last resend, for V13.
    private var guestSessionsLeftView = 0
    /// T4: set the moment a dashboard shows this connection's project set changed (`noteGuestProjectSet`), for a guest whose
    /// grant names projects, and cleared only when the host's re-read keys arrive (`noteGuestProjectKeys`). While it is
    /// set the keys in `guestProjectKeysCache` are known to be old: `cachedGuestProjectKeys()` answers none and
    /// `guestBroadcast` sends this guest nothing that depends on them, so nothing is shown that the grant may no longer
    /// allow. The periodic read never sets it.
    ///
    /// Which read clears it is decided by a generation fence (`SyncHost.requestGuestProjectKeysRefresh()` returns the
    /// bumped generation; a read carries the generation current when it STARTED): the mark needs a read at or after
    /// `guestKeysNeededGeneration`, and none can satisfy it while a request for that generation is still being made
    /// (`guestKeysRequestsInFlight`, the window in which the generation is not known yet). Keys read before the project
    /// set changed never clear it.
    private var guestKeysStale = false
    private var guestKeysNeededGeneration: UInt64 = 0
    private var guestKeysRequestsInFlight = 0
    /// The newest read, not yet applied, that arrived while the mark could not be cleared by it (a request for the
    /// generation being in flight): applied when the generation is known if it satisfies the mark by then.
    private var guestKeysDeferred: (generation: UInt64, keys: [GuestProjectKey])?
    /// T4: the guest was served an empty or withheld dashboard while its keys were stale; the catch-up resend owes one.
    private var guestDashboardOwed = false
    /// Whether the authenticated peer advertised `WireClientCapabilities.canCast` (mesh
    /// casting). An old client would `.unknown`-drop a cast anyway; the gate saves the metered
    /// relay bytes.
    private var clientCasts = false
    /// Whether this client mirrors Hydrangea shards (`WireClientCapabilities.canMirrorHydrangea`) —
    /// gates the `hydrangeaHeadAdvanced` push (HYDRANGEA_SHARDING §8.2; phones never set it, D13).
    private var clientMirrorsHydrangea = false
    /// Receive-direction negotiation for duplicate project-content bare keys. Legacy clients get
    /// only their own compatibility lane, stripped of the new optional fields.
    private var clientReadsHydrangeaWriterHeads = false
    /// Whether this connection's `Welcome` actually carried an Intelligence ladder — i.e. we
    /// advertised `canRouteIntelligence` when it handshook. Gates the `intelligenceCatalog` push:
    /// a client that never received a ladder has no rail to refresh, and the frame would be
    /// metered relay bytes for nothing. Recorded at hello rather than re-read per broadcast so a
    /// client can't start receiving refreshes for a rail its welcome never gave it.
    private var clientRoutesIntelligence = false
    private var clientServesTreeApprovals = false
    private var clientRoutesAppMessages = false
    private var clientServesUnifiedProjection = false
    /// Whether the client's decoder knows the A4 step markers (`canReceiveStepEvents`). False ⇒
    /// every outbound transcript event of those kinds is downconverted to `raw` (`outboundMessage`).
    private var clientReceivesStepEvents = false
    /// Whether the client's stream decoder knows `trace` (`canServeHydrangeaTrace`, C3 §3.3). False
    /// ⇒ every `trace` head is removed from heads replies and head-advanced pushes, because the
    /// client decodes heads all-or-nothing and one unknown stream would fail its whole exchange.
    private var clientServesHydrangeaTrace = false
    /// Whether the client reassembles a paged heads reply (`canPageHydrangeaHeads`). False ⇒ a
    /// snapshot over the frame cap is answered with an empty heads reply, never in part.
    private var clientPagesHydrangeaHeads = false
    /// Whether the client completes bounded retention from the roots view
    /// (`canPageHydrangeaRetentionRoots`). Every head is bounded either way; this decides only
    /// whether its full count and digest are stated (`boundedRetention`).
    private var clientPagesHydrangeaRetentionRoots = false
    /// Whether the client applies `unchangedProjects` (`canDigestHydrangeaHeads`). False ⇒ its
    /// `projectDigests` are ignored and every project's heads are sent.
    private var clientDigestsHydrangeaHeads = false
    /// Whether the client decodes a byte string where it expects `Data` (`canReceiveByteStrings`).
    /// True ⇒ every frame to it is sealed with `CBOREncoder.Options.dataAsByteString`, about half
    /// the bytes for lane ops and shard blobs; false ⇒ `Data`'s integer array, which an older
    /// decoder requires.
    private var clientReceivesByteStrings = false
    private var appEventTask: Task<Void, Never>?
    /// This connection's live-view scheduler (docs/REMOTE_LIVE_VIEWS.md §4). Created at hello only
    /// when we advertise `canServeLiveViews` and the client advertised `canReceiveLiveViews`; nil
    /// means every `view*` verb is answered `unsupported`.
    private var liveViews: LiveViewMux?
    /// Whether both ends of this connection can run the direct-path upgrade (Hydrangea direct,
    /// SYNC §3.3): the peer advertised `canDirectConnect`, we advertise it, and the connection
    /// arrived on the relay wrapped in a `MultipathFrameChannel`. Set (and the mux armed) at
    /// hello; gates the `directOffer`/`directSelect` verbs.
    private var clientDirectConnects = false
    /// Set once the peer sent `castSubscribe` — live casts flow only after the subscribe, so
    /// the catch-up pass and the live tail share one starting point.
    private var castSubscribed = false
    /// The channel filter from the subscribe; nil = every channel at the peer's scope.
    private var castChannels: Set<String>?
    /// The intelligence-worker profile the peer advertised (`canProvideIntelligence` +
    /// `intelligenceProfile`, HYDRANGEA_RUNNER §5) — non-nil registers it with the host's
    /// mesh AFM queue. A capability bit without a profile (an older or minimal client) is
    /// synthesized from the peer kind: a Mac is desktop-class, anything else mobile.
    private var clientIntelligenceProfile: IntelligenceWorkerProfile?
    /// The in-flight enrollment of this connection as a mesh AFM worker, nil when the peer
    /// never offered execution. `close()` awaits it before withdrawing, so the enroll/withdraw
    /// pair can never invert — a fast connect→drop must not leave a ghost worker the queue
    /// keeps placing jobs on.
    private var intelligenceWorkerRegistration: Task<Void, Never>?
    private var subscriptions: [SessionID: Verbosity] = [:]
    private var closed = false

    // Inbound liveness (the host-side mirror of `SyncClient`'s keepalive). No transport reliably
    // signals a *silently* dead peer: the host's accepted LAN socket has no app-visible EOF when a
    // phone is suspended mid-flight, and the tailnet fd is a raw socketpair a half-open WireGuard
    // tunnel never EOFs — so `messageLoop` would block forever and the handler would linger,
    // reporting a gone device as still connected (suppressing its approval wakes + the LAN-drop
    // reconnect nudge). A live peer always sends *something* well within the deadline — every
    // `SyncClient` pings every 20s — so a lapse means the peer is gone: tear the zombie down. Any
    // inbound frame (a ping, a real message, a handshake step) refreshes `lastInboundAt`.
    private let livenessDeadline: Duration
    private var lastInboundAt: ContinuousClock.Instant?
    /// Refuse a v2 preamble (the `v2Emit` kill switch, host side; see `SyncHost`).
    private let refusesV2Offers: Bool
    private var livenessTask: Task<Void, Never>?

    // Outbound backpressure. `send` never blocks and the liveness watch only catches a *silent*
    // peer, so a peer that keeps pinging but drains slower than the host writes (a phone on a
    // lossy AWDL link) queued sends in process memory without bound: on 2026-10-19 one such link
    // grew the canary to a 99 GiB footprint until jetsam killed it. These guards read the
    // channel's `outboundBacklogBytes` (channels that can't tell report nil and get none):
    //  - A wholesale snapshot the host pushes (`sessionList` fan-out, `dashboard`: the client
    //    replaces its copy with each one) is not queued behind earlier frames while the backlog
    //    exceeds `snapshotDeferBacklogBytes`. It is marked owed, and one current copy, re-read
    //    from the bridge, is sent once the backlog drains. An explicit `listSessions` is answered
    //    at once: it is the viewer's chat list, one per request, and deferring it showed a
    //    connected peer with no chats for as long as a bulk stream kept the link behind.
    //  - Bulk streams (lane frames, transcript fetches) pause while the backlog is above
    //    `bulkHighWater` (`SyncHost.defaultBulkBacklogHighWater`) and resume, where they left
    //    off, once it is back at `bulkLowWater` (`waitForOutboundCapacity`). Without this a bulk
    //    stream refilled the queue on every reconnect (the 2026-10-22 backlog-shed loop).
    //  - Past `outboundBacklogLimit` (`SyncHost.defaultOutboundBacklogLimit`) the connection is
    //    closed only once the transport has written none of the backlog for
    //    `outboundStallWindow`: a slow link that is draining keeps its connection. Past
    //    `outboundBacklogHardLimit` it is closed regardless, the memory backstop. The client
    //    reconnects and resyncs, which costs a reconnect instead of the host's memory.
    static let snapshotDeferBacklogBytes = 2 * 1024 * 1024
    private static let mebibyte = 1024 * 1024
    /// The length prefix every channel adds to a sealed frame, counted in its backlog.
    private static let lengthPrefixBytes = 4
    static let snapshotFlushInterval: Duration = .milliseconds(200)
    /// How often the backlog watch samples the channel while the backlog is up.
    static let backlogWatchInterval: Duration = .milliseconds(100)
    private let outboundBacklogLimit: Int
    private let outboundBacklogHardLimit: Int
    private let outboundStallWindow: Duration
    private let bulkHighWater: Int
    // The byte allowance this connection charges. Bulk producers (`streamTranscript`) reserve from
    // `account` before encoding a batch; every control send is checked against it (`send`) and a
    // connection that would pass the peer's 256 MiB or the process's 1 GiB is shed. `account` is
    // anonymous until the handshake authenticates the device, then shared by all that device's
    // connections and transports.
    private let budget: OutboundByteBudget
    private var account: OutboundByteAccount
    /// The largest transcript batch reserved up front: a frame is at most this long. Clamped to
    /// the budget's bulk limits so a small injected budget still admits (and so gates) a batch.
    private var transcriptBatchEstimate: Int {
        let bulkLimit = min(
            budget.peerLimit - budget.peerHeadroom, budget.processLimit - budget.processHeadroom)
        return max(0, min(WireFraming.maxFrameSize, bulkLimit))
    }
    /// Where paused bulk streams resume: half the high-water mark, so a link hovering at the mark
    /// does not wake and park its streams (and log) once per frame.
    private var bulkLowWater: Int { bulkHighWater / 2 }
    private var shedForBacklog = false
    /// Bulk streams parked by `waitForOutboundCapacity`, resumed with true on release, with false
    /// when the connection closes.
    private var capacityWaiters: [CheckedContinuation<Bool, Never>] = []
    private var bulkPaused = false
    private var bulkPausedAt: ContinuousClock.Instant?
    /// While bulk streams are paused: when the transport last wrote any of the backlog (or the
    /// pause began). A pause that sees nothing written for `bulkNoProgressDeadline` closes the
    /// connection, whatever its size: below the limit nothing else would ever give its bytes back.
    private var bulkProgressAt: ContinuousClock.Instant?
    private let bulkNoProgressDeadline: Duration
    /// When the backlog was last empty or last had something written: its oldest byte has waited
    /// at least since then (diagnostics; nil while nothing is queued).
    private var backlogProgressAt: ContinuousClock.Instant?
    /// The backpressure clock (`ContinuousClock.now` outside tests).
    private let backpressureNow: @Sendable () -> ContinuousClock.Instant
    /// `run` is awaiting `host.register`: a close meanwhile leaves the unregister to `run`, so the
    /// host never registers a handler after it was unregistered.
    private var registering = false
    private var backlogWatchTask: Task<Void, Never>?
    // Progress, from the backlog the channel reports and the bytes this handler handed it: what
    // the last sample saw plus what was sent since, less what it reports now, is what the
    // transport wrote meanwhile. Framing bytes are not counted here, so the estimate errs low:
    // it never reports progress that did not happen.
    private var lastBacklogSample = 0
    private var bytesSentSinceSample = 0
    /// When the backlog, above `outboundBacklogLimit`, last made progress (or first went over).
    private var backlogStallSince: ContinuousClock.Instant?
    /// Bytes sent per message kind since the backlog last stood at `backlogWatchFloor` or below:
    /// the shed log line's account of what filled the queue (kinds and sizes, never payloads).
    private var queuedBytesByKind: [String: Int] = [:]
    /// The backlog above which the watch runs: the low-water mark, or a limit set below it.
    private var backlogWatchFloor: Int { min(bulkLowWater, outboundBacklogLimit) }

    private enum WholesaleSnapshot: CaseIterable { case sessionList, dashboard }
    private var owedSnapshots: Set<WholesaleSnapshot> = []
    /// Bumped by every `sendSnapshot`, so a flush whose bridge read was overtaken by a newer
    /// snapshot (sent or owed) does not send its older copy after it.
    private var snapshotRevisions: [WholesaleSnapshot: Int] = [:]
    private var snapshotFlushTask: Task<Void, Never>?

    // A minimal single-consumer async FIFO. A detached pump task owns the (non-Sendable)
    // stream iterator and feeds frames in; `nextFrame()` is the actor-isolated consumer.
    // This keeps iteration out of the actor's isolation region (which Swift 6 forbids for a
    // stored mutating iterator) while serializing consumption.
    private var pending: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var inboundFinished = false

    private func feed(_ frame: Data) {
        lastInboundAt = ContinuousClock.now  // any inbound frame proves the peer is still alive
        if let w = waiter { waiter = nil; w.resume(returning: frame) }
        else { pending.append(frame) }
    }
    private func finishInbound() {
        inboundFinished = true
        if let w = waiter { waiter = nil; w.resume(returning: nil) }
    }
    private func nextFrame() async -> Data? {
        if !pending.isEmpty { return pending.removeFirst() }
        if inboundFinished { return nil }
        return await withCheckedContinuation { continuation in waiter = continuation }
    }
    private func startPump() {
        let frames = connection.frames()
        Task { [weak self] in
            for await frame in frames { await self?.feed(frame) }
            await self?.finishInbound()
        }
    }

    init(
        connection: any FrameChannel, bridge: any SyncHostBridge,
        identity: DeviceIdentity, store: any PairedDeviceStore, host: SyncHost,
        livenessDeadline: Duration = .seconds(60),
        refusesV2Offers: Bool = false,
        outboundBacklogLimit: Int = SyncHost.defaultOutboundBacklogLimit,
        outboundStallWindow: Duration = SyncHost.defaultOutboundBacklogStallWindow,
        bulkHighWater: Int = SyncHost.defaultBulkBacklogHighWater,
        budget: OutboundByteBudget = .process,
        bulkNoProgressDeadline: Duration = SyncHost.defaultBulkNoProgressDeadline,
        pairingAnswerCap: Duration = ConnectionHandler.defaultPairingAnswerCap,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.pairingAnswerCap = pairingAnswerCap
        self.connection = connection
        self.budget = budget
        self.bulkNoProgressDeadline = bulkNoProgressDeadline
        self.backpressureNow = now
        // Until the handshake names the device, this connection's bytes count in the process total
        // on an anonymous account (`handshake()` re-binds it to the device's shared one).
        let anonymous = budget.anonymousAccount()
        self.account = anonymous
        connection.bindOutboundAccount(anonymous)
        self.transport = connection.transport
        self.bridge = bridge
        self.identity = identity
        self.store = store
        self.host = host
        self.livenessDeadline = livenessDeadline
        self.refusesV2Offers = refusesV2Offers
        self.outboundBacklogLimit = outboundBacklogLimit
        self.outboundBacklogHardLimit =
            outboundBacklogLimit * SyncHost.outboundBacklogHardLimitMultiplier
        self.outboundStallWindow = outboundStallWindow
        self.bulkHighWater = bulkHighWater
    }

    var peerDescription: String { connection.peerDescription }

    /// The multipath mux this connection rides, when `SyncHost.accept` wrapped it (relay
    /// connections with the direct path enabled). `nonisolated`: `connection` is immutable,
    /// and `SyncHost`'s upgrade coordinator reads this without hopping the actor.
    nonisolated var muxChannel: MultipathFrameChannel? { connection as? MultipathFrameChannel }

    /// The authenticated device id (set during the handshake preamble) — the host uses it
    /// to skip pushing to phones that already hold a live socket.
    func connectedDeviceID() -> String { deviceID }

    /// The authenticated peer's `ResponderLabel` — its paired name (falling back to its device
    /// kind) plus the short fingerprint of its identity key — stamped as `decidedBy` when it
    /// answers an approval. The `deviceID` is the full host id (SHA-256 hex of the static key),
    /// whose 16-char prefix is exactly that key's fingerprint.
    private func responderLabel() async -> String {
        let paired = await store.device(deviceID)?.label
        let name = paired.flatMap { $0.isEmpty ? nil : $0 } ?? peerKind.displayName
        return ResponderLabel.compose(name: name, fingerprint: String(deviceID.prefix(16)))
    }

    // MARK: - Lifecycle

    func run() async {
        startPump()
        // Watch liveness across the whole lifetime — a peer that opens a socket and then goes silent
        // (a stalled handshake, or a suspended phone mid-session) is reaped rather than lingering.
        startLivenessWatch()
        do {
            let secure = try await handshake()
            self.session = secure
            try await helloWelcome()
            // The connect push cap's window opens with the welcome (`connectCapAdmits`).
            connectedAt = backpressureNow()
            // A connection closed during the handshake (liveness, a shed) is never registered.
            guard !closed else { throw SyncTransportError.connectionClosed }
            registering = true
            await host?.register(self, deviceID: deviceID)
            registering = false
            if closed {
                // Closed while registering: `close` left the unregister to this, so it lands after
                // the register and the host keeps no handler for a closed connection.
                await host?.unregister(self, deviceID: deviceID)
                throw SyncTransportError.connectionClosed
            }
            // Tenancy plan §7.1 (critic): `helloWelcome` read the pin before the registration, and
            // `SyncHost.reauthorizeGuests()` walks only registered handlers, so a revocation or a grant
            // revision that landed in between is caught here, once.
            if await reauthorize() { throw SyncTransportError.connectionClosed }
            startAppEventStreamIfNegotiated()
            registerIntelligenceWorkerIfOffered()
            try await messageLoop()
        } catch let error as WireError {
            sendIfPossible(.error(error))
        } catch {
            // Transport/handshake failure: nothing more we can say securely.
        }
        await close()
    }

    /// Idempotent, whatever closes it (the transport ending, liveness, a shed, a stuck pause, a
    /// dedup, `SyncHost.stop`): the first call releases everything this connection holds and the
    /// rest return at once. Bulk streams parked on capacity resume with false, so a lane sink
    /// reports the connection gone and its outbox releases what it reserved; the channel's close
    /// gives the backlog's bytes back to the account (`OutboundBacklog.close`, itself once only).
    func close() async {
        guard !closed else { return }
        closed = true
        if peerIsGuest {
            GuestServingPolicy.logRefusalCounts(deviceID: deviceID, counts: guestRefusalCounts)
        }
        livenessTask?.cancel(); livenessTask = nil
        snapshotFlushTask?.cancel(); snapshotFlushTask = nil
        owedSnapshots.removeAll()
        backlogWatchTask?.cancel(); backlogWatchTask = nil
        transcriptFetchTask?.cancel(); transcriptFetchTask = nil
        deferredTranscripts.removeAll()
        for paging in hydrangeaHeadsPaging.values { paging.task.cancel() }
        hydrangeaHeadsPaging.removeAll()
        headAdvanceFlushTask?.cancel(); headAdvanceFlushTask = nil
        heldHeadAdvances.removeAll()
        heldHeadAdvanceOrder.removeAll()
        resumeCapacityWaiters(false)
        appEventTask?.cancel(); appEventTask = nil
        liveViews?.shutdown(); liveViews = nil
        withdrawIntelligenceWorker()
        // Mid-register, `run` unregisters once the register has landed.
        if !registering { await host?.unregister(self, deviceID: deviceID) }
        // Closing the channel drops its write queue and releases whatever it still charged to
        // `account`; a stream parked on `account.reserve` was cancelled above and resolved nil.
        connection.close()
    }

    // MARK: - Inbound liveness watchdog

    /// Begin watching for a silently-dead peer: if no inbound frame arrives within `livenessDeadline`
    /// the connection is torn down (→ `unregister`), so the host stops treating a gone device as
    /// connected. Ticks on a fraction of the deadline so detection lands within ~1.5× it.
    private func startLivenessWatch() {
        lastInboundAt = ContinuousClock.now
        let interval = min(livenessDeadline, .seconds(20))
        livenessTask?.cancel()
        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                let dead = await self?.reapIfStale() ?? true
                if dead { break }
            }
        }
    }

    /// One liveness tick: tear the connection down if nothing has arrived within the deadline.
    /// Returns whether it was reaped (ends the watch loop).
    private func reapIfStale() async -> Bool {
        guard !closed else { return true }
        // T3-12: a joiner waiting on the user's pairing answer sends nothing until its `Welcome`;
        // the bridge's deadline bounds the wait, and the watchdog restarts from the answer.
        guard !awaitingPairingAnswer else { return false }
        if let last = lastInboundAt, last.duration(to: ContinuousClock.now) > livenessDeadline {
            await close()
            return true
        }
        return false
    }

    /// T3-12: the pause starts before the bridge is asked (`decideInboundPairing`, or `approveMacPairing` for a kind
    /// promotion) and ends when it answers, whatever the answer; the watchdog then counts from the answer.
    private func beginAwaitingPairingAnswer() { awaitingPairingAnswer = true }

    private func pairingAnswerReturned() {
        awaitingPairingAnswer = false
        lastInboundAt = ContinuousClock.now
    }

    /// T3 (finding 5): the default `pairingAnswerCap`, 135 s, a little above the node's 120 s deadline on the ask.
    static let defaultPairingAnswerCap: Duration = .seconds(135)

    /// Asks the bridge for a pairing answer under the T3-12 pause, bounded by `pairingAnswerCap`: when the cap passes
    /// first the answer is `capped` (a decline) and the bridge's call is cancelled and left to finish on its own.
    private func awaitPairingAnswer<Answer: Sendable>(
        capped: Answer, _ ask: @escaping @Sendable () async -> Answer
    ) async -> Answer {
        beginAwaitingPairingAnswer()
        let race = PairingAnswerRace<Answer>()
        let asking = Task { race.settle(await ask(), capped: false) }
        let cap = pairingAnswerCap
        let timer = Task {
            try? await Task.sleep(for: cap)
            guard !Task.isCancelled else { return }
            race.settle(capped, capped: true)
        }
        let (answer, wasCapped) = await race.value()
        asking.cancel()
        timer.cancel()
        pairingAnswerReturned()
        if wasCapped {
            MeshRosterLog.notice(
                "pairing: \(MeshRosterLog.shortID(deviceID)) not answered within "
                    + "\(cap.components.seconds) s: declined")
        }
        return answer
    }

    /// Whether the joiner is gone: the connection was closed (liveness, a shed, `SyncHost.stop`) or its inbound side
    /// ended (the joiner closed its socket, which `finishInbound` records while the watchdog is paused).
    private var joinerLeft: Bool { closed || inboundFinished }

    // MARK: - Handshake routing (SYNC §4.2/§4.3)

    /// The largest plaintext preamble frame decoded. The preamble is read before any authentication, and the parser
    /// builds a tree of tens of bytes per input byte, so an unauthenticated frame of the transport's 16 MiB would cost
    /// hundreds of megabytes. A real one is a three-key map: 103 bytes (`pair`) or 108 (`reconnect`) with a 64-character
    /// hex device ID, 75 or 80 with a 36-character UUID, the same in both wire dialects and at protocol version 1 or 2.
    /// 4 KiB leaves room for a device ID of several kilobytes.
    static let maximumPreambleBytes = 4096

    private func handshake() async throws -> SecureSession {
        guard let preFrame = await nextFrame() else { throw SyncTransportError.connectionClosed }
        guard preFrame.count <= Self.maximumPreambleBytes else {
            throw WireError(code: .malformed, message: "handshake preamble too large")
        }
        let preamble = try CBORDecoder().decode(HandshakePreamble.self, from: preFrame)
        guard let dialect = HydrangeaWireDialect(protocolVersion: preamble.protocolVersion) else {
            throw WireError(code: .protocolVersion, message: "handshake protocol mismatch")
        }
        // The `v2Emit` kill switch, host side: a device that switched v2 off explicitly refuses
        // a v2 offer before any Noise traffic, so the dialer's stage-based redial lands it on v1.
        // Unset (the default) keeps accepting both dialects.
        if refusesV2Offers, preamble.protocolVersion > SyncProtocol.legacyVersion {
            throw WireError(code: .protocolVersion, message: "handshake protocol mismatch")
        }
        protocolVersion = preamble.protocolVersion
        wireDialect = dialect
        deviceID = preamble.deviceID

        let driver: HandshakeDriver
        var expectedStatic: Data?
        switch preamble.mode {
        case .pair:
            guard let psk = await host?.activePairingSecret() else {
                throw WireError(code: .unauthorized, message: "no pairing in progress")
            }
            pairingHandshake = true
            // Owner decision z: the host's own local renderer pairs with a marked code over the loopback
            // interface. Which code this handshake used is read here, from the secret the responder keys
            // Noise with, so a joiner that completes the handshake has proven it holds exactly that secret.
            if await host?.isLocalRendererSecret(psk) == true {
                if Self.isLoopbackPeer(connection.peerDescription, transport: connection.transport) {
                    localRendererPSK = psk
                } else {
                    MeshRosterLog.notice(
                        "pairing: \(MeshRosterLog.shortID(deviceID)) used the local renderer code "
                            + "from a non-loopback peer: asks like any other")
                }
            }
            driver = NoiseSession.makeResponder(identity: identity, psk: psk)
        case .reconnect:
            guard let device = await store.device(preamble.deviceID) else {
                throw WireError(code: .unauthorized, message: "unknown device")
            }
            expectedStatic = device.staticPublicKey
            grantedScope = device.scope
            driver = NoiseSession.makeResponder(identity: identity, psk: nil)
        }

        while !driver.isComplete {
            if driver.isMyTurnToWrite {
                connection.send(try driver.write())
            } else {
                guard let frame = await nextFrame() else { throw SyncTransportError.connectionClosed }
                _ = try driver.read(frame)
            }
        }
        let secure = try driver.session()

        // Reconnect: the recovered peer static must match the pin (revocation gate).
        if preamble.mode == .reconnect, secure.remoteStaticKey != expectedStatic {
            throw WireError(code: .unauthorized, message: "device key mismatch")
        }
        // The peer is authenticated: charge its device's shared allowance from here on (pending
        // bytes move off the anonymous account). Bound only now, so an unauthenticated preamble
        // naming someone else's device ID cannot spend that device's budget.
        let deviceAccount = budget.account(peer: deviceID)
        account = deviceAccount
        connection.bindOutboundAccount(deviceAccount)
        return secure
    }

    /// Whether a channel's `peerDescription` ("127.0.0.1:51900", "[::1]:51900", "::1:51900" or
    /// "[::ffff:127.0.0.1]:51900") names a loopback address on a transport that can carry one. The transports expose
    /// no structured peer address, only this log string, so the parse is strict and fails closed: anything it does not
    /// recognise ("lan", "relay", a host name, a tailnet or LAN address) reads as not loopback. A relay or tailnet channel
    /// never counts, whatever it says.
    ///
    /// SwiftNIO's own rendering of an accepted socket's address, which the Windows host daemon's loopback listener reports
    /// (`String(describing: channel.remoteAddress)`), is accepted too, in exactly its documented form for an address with
    /// no host name: `[IPv4]<dotted quad>:<port>` or `[IPv6]<inet_ntop form>:<port>`, the port 1 to 5 decimal digits up to
    /// 65535. So `[IPv4]127.0.0.1:51900`, `[IPv6]::1:51900` and `[IPv6]::ffff:127.0.0.1:51900` are loopback; a named
    /// form (`[IPv4]localhost/127.0.0.1:1`), `[UDS]…`, a scope, an empty or non-numeric port and trailing text are not.
    static func isLoopbackPeer(_ description: String, transport: SyncTransportHint?) -> Bool {
        if let transport, transport != .lan { return false }
        for (tag, isV6) in [("[IPv4]", false), ("[IPv6]", true)] where description.hasPrefix(tag) {
            let rest = description.dropFirst(tag.count)
            guard let colon = rest.lastIndex(of: ":") else { return false }
            let address = String(rest[rest.startIndex..<colon]).lowercased()
            let port = rest[rest.index(after: colon)...]
            guard (1...5).contains(port.count), port.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let number = Int(port), number <= 65_535,
                  address.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":") })
            else { return false }
            if !isV6 { return !address.contains(":") && isLoopbackIPv4Address(address) }
            if address == "::1" || address == "0:0:0:0:0:0:0:1" { return true }
            guard address.hasPrefix("::ffff:") else { return false }
            return isLoopbackIPv4Address(String(address.dropFirst("::ffff:".count)))
        }
        var host = Substring(description)
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            host = host[host.index(after: host.startIndex)..<close]
        } else if let colon = host.lastIndex(of: ":") {
            // "a.b.c.d:port", or an unbracketed IPv6 address followed by ":port" (Network.framework's rendering).
            host = host[host.startIndex..<colon]
        } else {
            return false
        }
        if let scope = host.firstIndex(of: "%") { host = host[host.startIndex..<scope] }
        let lowered = host.lowercased()
        if lowered == "::1" || lowered == "0:0:0:0:0:0:0:1" { return true }
        if lowered.hasPrefix("::ffff:") {
            return isLoopbackIPv4Address(String(lowered.dropFirst("::ffff:".count)))
        }
        return isLoopbackIPv4Address(lowered)
    }

    /// A dotted quad (four decimal octets of one to three digits, each at most 255) in 127.0.0.0/8.
    private static func isLoopbackIPv4Address(_ text: String) -> Bool {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let values = octets.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(part), value <= 255 else { return nil }
            return value
        }
        return values.count == 4 && values[0] == 127
    }

    // MARK: - hello / welcome

    private func helloWelcome() async throws {
        guard let frame = await nextFrame() else { throw SyncTransportError.connectionClosed }
        let msg = try open(frame)
        guard case .hello(let hello) = msg else {
            throw WireError(code: .malformed, message: "expected hello")
        }
        guard hello.protocolVersion == protocolVersion else {
            throw WireError(code: .protocolVersion, message: "protocol mismatch")
        }
        // Channel gate: the remote must be built from a channel compatible with this host's
        // (`ReleaseChannel.isCompatible`). Skipped when either side hasn't declared one (a
        // host without a channel, or a remote that predates the field).
        let hostChannel = await bridge.releaseChannel
        if let hostChannel, let deviceChannel = hello.channel, !hostChannel.isCompatible(with: deviceChannel) {
            throw WireError(
                code: .channelMismatch,
                message: "remote is a \(deviceChannel.rawValue) build; this host is \(hostChannel.rawValue)")
        }
        let now = Date()
        // What the peer says it is (mesh P4). A pre-mesh iPhone omits it → `.iphone`.
        let peerKind = hello.kind
        self.peerKind = peerKind
        self.deviceName = hello.deviceLabel
        self.clientSyncsRoster = hello.clientCaps?.canSyncRoster ?? false
        self.clientHoldsGuests = hello.clientCaps?.canHoldGuests ?? false
        self.clientEnforcesGuests = hello.clientCaps?.canEnforceGuests ?? false
        self.clientHoldsVaultEntries = hello.clientCaps?.canHoldVaultEntries ?? false
        self.clientCasts = hello.clientCaps?.canCast ?? false
        self.clientMirrorsHydrangea = hello.clientCaps?.canMirrorHydrangea ?? false
        self.clientReadsHydrangeaWriterHeads =
            hello.clientCaps?.canReadHydrangeaWriterHeads ?? false
        self.clientReceivesStepEvents = hello.clientCaps?.canReceiveStepEvents ?? false
        self.clientServesHydrangeaTrace = hello.clientCaps?.canServeHydrangeaTrace ?? false
        self.clientPagesHydrangeaHeads = hello.clientCaps?.canPageHydrangeaHeads ?? false
        self.clientPagesHydrangeaRetentionRoots =
            hello.clientCaps?.canPageHydrangeaRetentionRoots ?? false
        self.clientDigestsHydrangeaHeads = hello.clientCaps?.canDigestHydrangeaHeads ?? false
        self.clientReceivesByteStrings = hello.clientCaps?.canReceiveByteStrings ?? false
        // Offered AFM execution (HYDRANGEA_RUNNER §5): remember the worker profile so
        // `SyncHost.register` can enroll this device in the mesh intelligence queue.
        if hello.clientCaps?.canProvideIntelligence == true {
            self.clientIntelligenceProfile = hello.clientCaps?.intelligenceProfile
                ?? IntelligenceWorkerProfile(
                    deviceClass: peerKind.canOwnSessions ? .desktop : .mobile)
        }
        let peerCaps = PeerCapabilities(
            canHost: hello.clientCaps?.canHost ?? false,
            canRunAgents: hello.clientCaps?.canRunAgents ?? false)
        // Fleet-gate evidence (SDK design §7.1.1, §7.4 steps 2/5). This is the only site that
        // refreshes a host's durable row for an *inbound* peer, and it sees nothing but
        // `hello.clientCaps` — which is exactly why the capability rides `WireClientCapabilities`
        // and not only `WireCapabilities`. Recorded, never acted on: nothing in this slice reads it
        // as a gate, and the crypto floor stays down until the owner raises it deliberately.
        // A client that sends no `clientCaps` at all is a pre-mesh build, hence the v1 ceiling.
        let advertisesSealedV2 = hello.clientCaps?.canOpenSealedV2 ?? false
        // Same evidence, same shape, for the retained-restore-roots capability: recorded here and
        // folded through the one merge rule, never read as a gate in this slice.
        let advertisesRetainedRestore =
            hello.clientCaps?.canRestoreHydrangeaRetainedRootsV1 ?? false
        let peerObservation = PeerWireObservation(
            canOpenSealedV2At: advertisesSealedV2 ? now : nil,
            lastAdvertisedCanOpenSealedV2: advertisesSealedV2,
            canRestoreHydrangeaRetainedRootsV1At: advertisesRetainedRestore ? now : nil,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: advertisesRetainedRestore,
            maxDecodableWireDialect: hello.clientCaps?.maxDecodableWireDialect
                ?? HydrangeaWireDialect.v1.rawValue,
            negotiatedWireDialect: hello.protocolVersion,
            channel: hello.channel,
            hydrangeaStorage: hello.clientCaps?.hydrangeaStorage,
            observedAt: now,
            // Live, not sticky: `MeshRosterMerge` reads it as the sender's bit (rule 7).
            lastAdvertisedCanHoldGuests: clientHoldsGuests,
            lastAdvertisedCanHoldVaultEntries: clientHoldsVaultEntries)
        // The signed grant this connection's `Welcome` carries: set only for a guest.
        var welcomeGrant: GuestGrant?
        let existingPin = await store.device(deviceID)
        // T3-13: a hold (a grantless guest pinned from a roster, not by the user) met by a pairing
        // handshake (the joiner holds this host's code) is answered as a fresh pairing: the user
        // chooses member or guest. Refusing it as "awaiting confirmation" would leave a Mac that
        // joined through a runner's code no way to become a member, since a member is made only by
        // a pairing. Its static key must still be the held one (checked below).
        let pairingAHold = pairingHandshake
            && existingPin.map { $0.isGuest && $0.grant == nil } == true
        if let existing = existingPin, !pairingAHold {
            // The deviceID is the client's plaintext preamble claim; only the pinned static key
            // is authenticated. A reconnect (IK) already proved key possession above, but a
            // *pairing* (XXpsk0) party may put any deviceID in the preamble — so before touching
            // an existing record, require the just-authenticated key to match its pin. Otherwise
            // a QR holder could claim a paired device's ID and hijack its record + registry slot.
            guard session!.remoteStaticKey == existing.staticPublicKey else {
                throw WireError(code: .unauthorized, message: "device key mismatch")
            }
            if let signingKey = hello.signingPublicKey {
                guard signingKey.count == 32,
                      existing.signingPublicKey == nil || existing.signingPublicKey == signingKey
                else { throw WireError(code: .unauthorized, message: "device signing key mismatch") }
            }
            // A guest is served only under a grant naming it (tenancy plan §3.5): one pinned
            // without a grant (introduced by a sender that predates guests) waits until a Mac
            // confirms it. Its declared kind counts for nothing: the pinned kind stands.
            if existing.isGuest {
                guard let grant = existing.grant, grant.deviceID == deviceID else {
                    throw WireError(
                        code: .unauthorized,
                        message: MeshPairing.guestAwaitingConfirmationMessage)
                }
                welcomeGrant = grant
                self.peerKind = existing.kind
                self.peerIsGuest = true
                self.peerGrant = grant
            }
            // A peer may not silently promote itself to a session-owning kind (mac/cloud) on a
            // later hello — that grant needs the same accepting-side confirm as a fresh mac
            // pairing (locked decision #4). A same-or-lower kind change is harmless. `headless`
            // counts as promoted from a phone (a member headless device may own sessions, §3.4),
            // and a guest never changes kind, so it is never asked about. Any change to `mac`
            // is a promotion too (T3, finding 3), `cloud` to `mac` included although both own
            // sessions: a member Mac introduces members (`MeshRosterMerge`, T3-10) and signs
            // grants other Macs accept, so a runner that reconnects as `mac` is asked about.
            let promotesKind = (peerKind.canOwnSessions && !existing.kind.canOwnSessions)
                || (peerKind == .headless && !existing.kind.canOwnSessions
                    && existing.kind != .headless)
                || (peerKind == .mac && existing.kind != .mac)
            if !existing.isGuest, promotesKind {
                let bridge = self.bridge
                let label = hello.deviceLabel
                let staticKey = session!.remoteStaticKey
                let promoted = deviceID
                let promotion = await awaitPairingAnswer(
                    capped: MacPairingApprovalOutcome.declined
                ) {
                    await bridge.approveMacPairing(
                        deviceID: promoted, label: label, staticPublicKey: staticKey)
                }
                // A peer that left while the user decided is not re-pinned as the new kind.
                guard !joinerLeft else { throw SyncTransportError.connectionClosed }
                switch promotion {
                case .approved:
                    break
                case .declined:
                    throw WireError(code: .unauthorized, message: MeshPairing.declinedMessage)
                case .busy:
                    throw WireError(
                        code: .pairingBusy, message: WireError.pairingBusyMessage)
                }
            }
            // Reconnect: refresh metadata, keep the pin + granted scope.
            var updated = existing
            updated.signingPublicKey = existing.signingPublicKey ?? hello.signingPublicKey
            updated.label = hello.deviceLabel
            // A guest's push token is neither stored nor forwarded (tenancy plan §7.1, table C):
            // wakes and the Live Activity glance are the whole mesh's aggregate.
            updated.pushToken = existing.isGuest ? nil : (hello.pushToken ?? existing.pushToken)
            updated.lastSeenAt = now
            // A guest's kind and capabilities are what was pinned; its hello cannot change them.
            if !existing.isGuest {
                updated.kind = peerKind
                updated.capabilities = peerCaps
            }
            // Merge per-field rather than replace: a reconnect hello sent before the peer's tailnet
            // node is up carries a LAN-only snapshot, and overwriting would drop the tailnet IP we
            // need to redial it off-LAN. See `PeerAddresses.merged(with:)`.
            if let incoming = hello.addresses {
                updated.addresses = existing.addresses?.merged(with: incoming) ?? incoming
            } else {
                updated.addresses = existing.addresses
            }
            // Sticky per `PeerWireObservation.merge` — a peer that rolls back to a build with no
            // v2 opener is reported as regressed, not silently erased (§7.1.1 "has been seen").
            updated.wireObservation =
                (existing.wireObservation ?? PeerWireObservation()).merging(peerObservation)
            await store.upsert(updated)
            grantedScope = existing.scope
        } else {
            // A held device re-pairing must hold the key it was held under; the record is replaced
            // only by the user's answer below.
            if let held = existingPin, session!.remoteStaticKey != held.staticPublicKey {
                throw WireError(code: .unauthorized, message: "device key mismatch")
            }
            if let signingKey = hello.signingPublicKey, signingKey.count != 32 {
                throw WireError(code: .unauthorized, message: "invalid device signing key")
            }
            // Pairing trust is chosen by the user for every new device, whatever kind it
            // declares (tenancy plan §4, §7.1; T3-6, T3-7, owner decision u): a Mac, a `headless`
            // device, a phone (a `Hello` with no `deviceKind` reads as `iphone`) and an unknown
            // kind all go through `decideInboundPairing`, where the user chooses member or guest.
            // There is no trust-on-first-use path. A node whose inbound policy auto-approves
            // answers at once, as before. QR-secret possession alone is never enough.
            var guestGrant: GuestGrant?
            // The one exception (owner decision z, 2026-11-12): the host's own local renderer, pairing over
            // the loopback interface with the code `SyncHost.beginPairing(localRenderer: true)` minted for
            // it, is a member without a sheet. Only a device the host has no record of qualifies (a held
            // or guest device pairing again is asked about like any other), and the code must still be
            // the live, marked one now, not merely when this connection handshook. The renderer has no
            // reason to request grants, so a hello that does is refused and nothing is pinned.
            var usesLocalRendererCode = false
            // The renderer declares `windows`. A kind that owns sessions (`mac`, `cloud`) or a `headless` node is
            // not a renderer, so it is not pinned without a sheet: it goes to the ordinary pairing below, which asks.
            let localRendererKindRefused = peerKind.canOwnSessions || peerKind == .headless
            if existingPin == nil, let code = localRendererPSK, localRendererKindRefused {
                if await host?.isLocalRendererSecret(code) == true {
                    MeshRosterLog.notice(
                        "pairing: \(MeshRosterLog.shortID(deviceID)) (\(peerKind.rawValue)) used the local renderer "
                            + "code with a kind that is not a renderer: asks like any other")
                }
            } else if existingPin == nil, let code = localRendererPSK,
               await host?.isLocalRendererSecret(code) == true
            {
                guard (hello.requestedGrants ?? []).isEmpty else {
                    MeshRosterLog.notice(
                        "pairing: \(MeshRosterLog.shortID(deviceID)) (\(peerKind.rawValue)) requested grants "
                            + "over the local renderer code: refused")
                    throw WireError(
                        code: .unauthorized, message: "the local renderer code carries no grants")
                }
                usesLocalRendererCode = true
            }
            let decision: InboundPairingDecision
            if usesLocalRendererCode {
                decision = .member
            } else {
                if peerKind != .mac {
                    MeshRosterLog.notice(
                        "pairing: \(MeshRosterLog.shortID(deviceID)) (\(peerKind.rawValue)) awaits approval")
                }
                let ask = InboundPairingAsk(
                    deviceID: deviceID, label: hello.deviceLabel,
                    staticPublicKey: session!.remoteStaticKey, kind: peerKind,
                    requestedGrants: hello.requestedGrants ?? [])
                // T3-12: the joiner is silent until its `Welcome`; do not reap it while the user decides.
                // Bounded here as well (T3, finding 5): an unanswered ask reads as declined.
                let bridge = self.bridge
                decision = await awaitPairingAnswer(capped: InboundPairingDecision.declined) {
                    await bridge.decideInboundPairing(ask)
                }
            }
            // A joiner that left while the user decided is not pinned and the code is not consumed,
            // whatever the answer. `closed` alone misses it: while the watchdog is paused the only
            // trace of a joiner closing its socket is the end of the inbound frames.
            guard !joinerLeft else { throw SyncTransportError.connectionClosed }
            switch decision {
            case .member:
                break
            case .guest(let grant):
                // Fail closed on a grant this host could not stand behind: it must name
                // this device and verify against this host's own signing key.
                guard grant.deviceID == deviceID, grant.grantedBy == identity.hostID,
                      grant.verify(signingPublicKey: identity.signingPublicKey)
                else {
                    throw WireError(code: .unauthorized, message: "invalid guest grant")
                }
                guestGrant = grant
            case .declined:
                throw WireError(code: .unauthorized, message: MeshPairing.declinedMessage)
            case .busy:
                throw WireError(
                    code: .pairingBusy, message: WireError.pairingBusyMessage)
            }
            // Checked again after the answer's own checks, before anything is stored: a connection
            // the joiner closed while the user decided is not pinned and the code is not consumed.
            guard !joinerLeft else { throw SyncTransportError.connectionClosed }
            // The local renderer's code is single use: taken here, with no suspension between the check and
            // the clear, so a second joiner that handshook with it meanwhile finds it gone and is refused.
            if usesLocalRendererCode, let code = localRendererPSK {
                guard await host?.claimLocalRendererSecret(code) == true else {
                    throw WireError(code: .unauthorized, message: "no pairing in progress")
                }
                MeshRosterLog.notice(
                    "pairing: \(MeshRosterLog.shortID(deviceID)) (\(peerKind.rawValue)) pinned as member: "
                        + "local renderer code")
            }
            // First pairing: pin the peer static we just authenticated. A member is a full
            // control-scope client (parity with the Mac), so grant up to control. A guest is
            // pinned at its grant's floor instead, never above it.
            grantedScope = guestGrant?.scopeFloor ?? min(hello.scopeClaim, .control)
            welcomeGrant = guestGrant
            if let guestGrant {
                self.peerIsGuest = true
                self.peerGrant = guestGrant
            }
            await store.upsert(PairedDevice(
                deviceID: deviceID, label: hello.deviceLabel,
                staticPublicKey: session!.remoteStaticKey,
                signingPublicKey: hello.signingPublicKey,
                scope: grantedScope,
                pushToken: guestGrant == nil ? hello.pushToken : nil,
                pairedAt: now, lastSeenAt: now,
                kind: peerKind, capabilities: peerCaps, addresses: hello.addresses,
                wireObservation: peerObservation,
                trust: guestGrant == nil ? nil : .guest, grant: guestGrant))
            // Pairing consumed; host can drop the QR. The local renderer's code was already taken above, and
            // this must not clear a code minted since.
            if !usesLocalRendererCode { await host?.didPair() }
        }
        welcomedGrantRevision = welcomeGrant?.revision
        await bridge.meshPeersChanged()

        // Record this phone's APNs topic (its bundle id) before registering its token, so the
        // relay addresses wake + Live Activity pushes to the right per-channel topic. Stored
        // independently of the device token — a phone may run a Live Activity without having
        // granted notification permission (so no device token), and its glance still needs the
        // topic. No-op when the relay isn't configured. Never for a guest (tenancy plan §7.1,
        // table C): it is woken by nothing and shown no glance.
        if !peerIsGuest {
            await host?.setPushTopic(deviceID: deviceID, topic: hello.pushTopic)
            // Mirror a fresh APNS token to the relay's out-of-band wake path (no-op when the
            // relay isn't configured).
            if let token = hello.pushToken, !token.isEmpty {
                await host?.didReceivePushToken(deviceID: deviceID, token: token)
            }
        }

        let capabilities = await bridge.capabilities
        // A guest gets no Intelligence ladder, no tree approvals and no app-message channel
        // (tenancy plan §7.1, tables A to C); its verbs for them are refused anyway.
        self.clientRoutesIntelligence = capabilities.canRouteIntelligence && !peerIsGuest
        self.clientServesTreeApprovals = capabilities.canServeTreeApprovals
            && hello.clientCaps?.canServeTreeApprovals == true && !peerIsGuest
        self.clientRoutesAppMessages = capabilities.canRouteAppMessages
            && hello.clientCaps?.canRouteAppMessages == true && !peerIsGuest
        self.clientServesUnifiedProjection = capabilities.canServeUnifiedProjection
            && hello.clientCaps?.canServeUnifiedProjection == true
        if capabilities.canServeLiveViews, hello.clientCaps?.canReceiveLiveViews == true {
            self.liveViews = makeLiveViewMux()
        }
        let bridgeHostInfo = await bridge.hostInfo
        // Stamped here, on the copy that goes into the Welcome and after the bridge (and the node
        // overlay that re-lists its fields) has produced `capabilities`, so no bridge can forget or
        // drop it: this handler decodes every `ClientMsg` with `CBORDecoder`, which reads a byte
        // string wherever it expects `Data` whether or not the client sent one (a fact about this
        // binary, like `canOpenSealedV2`). A client that sees it seals what it sends to this host on
        // this connection with `.dataAsByteString`; one that predates it never looks.
        var welcomeCapabilities = capabilities
        welcomeCapabilities.canReceiveByteStrings = true
        let welcome = Welcome(
            protocolVersion: protocolVersion,
            grantedScope: grantedScope,
            host: HostInfo(
                hostID: bridgeHostInfo.hostID,
                hostName: bridgeHostInfo.hostName,
                signingPublicKey: identity.signingPublicKey,
                appFacets: bridgeHostInfo.appFacets),
            capabilities: welcomeCapabilities,
            modelCatalog: await bridge.modelCatalog,
            // Only when we actually route: an empty catalog is what tells a remote to keep its
            // manual pickers, so projecting one we don't honor would show it a dead rail. A guest
            // gets none (tenancy plan §7.1, table C).
            intelligence: clientRoutesIntelligence
                ? await bridge.intelligenceCatalog : .empty,
            channel: hostChannel,
            addresses: await bridge.localAddresses,
            hostKind: (await bridge.hostKind).rawValue,
            // Stamp the account-level synced settings so a device starts from the host's truth
            // without waiting for a `HostMsg.settings` broadcast. Only when we actually sync them,
            // and never to a guest (N2).
            settings: capabilities.canSyncSettings && !peerIsGuest
                ? await bridge.syncedSettings : nil,
            // A guest learns its rights from the grant it was pinned under (tenancy plan §4).
            grant: welcomeGrant)
        send(.welcome(welcome))
        if peerIsGuest, let peerGrant {
            GuestServingPolicy.logServed(deviceID: deviceID, grant: peerGrant)  // G1
        }

        // Mesh "join": push our roster right after the welcome so a device that scanned a
        // *different* member (or reconnected) converges to the whole group. Gated both ways —
        // only when we serve rosters and the client advertised it can merge them. Filtered for
        // this recipient: a guest sees Macs only, a peer without `canEnforceGuests` sees no guest.
        if capabilities.canSyncRoster, clientSyncsRoster {
            send(.meshRoster(await rosterForPeer(await bridge.meshRoster())))
        }

        // Hydrangea direct (SYNC §3.3): arm the mux's control layer when both ends advertise
        // the upgrade and this connection actually rides one. The binding key is derived from
        // the Noise handshake hash, so the relay can't forge a switch/resync. Explicit
        // both-ways gating (not send-and-see): old hosts *error* on unknown ClientMsg tags.
        if capabilities.canDirectConnect, hello.clientCaps?.canDirectConnect == true,
           let mux = muxChannel, let session
        {
            mux.arm(bindingKey: MultipathFrameChannel.bindingKey(handshakeHash: session.handshakeHash))
            clientDirectConnects = true
        }
    }

    // MARK: - Message loop

    private func messageLoop() async throws {
        while let frame = await nextFrame() {
            let msg: ClientMsg
            do { msg = try open(frame) }
            catch where SecureSession.isAuthenticationFailure(error) {
                // The sender doesn't share this session's keys. On the relay a reconnecting
                // device keeps its routing tag, so its *fresh handshake* lands on this stale
                // handler — and every retry refreshes the liveness watchdog, so without this
                // the zombie eats the device's reconnects forever. Tear down: the close frees
                // the demux slot and the next inbound frame opens a fresh channel + handshake.
                throw SyncTransportError.connectionClosed
            }
            catch {
                noteUndecodableFrame(error)
                send(.error(WireError(code: .malformed, message: "undecodable frame")))
                continue
            }
            await dispatch(msg)
        }
    }

    private func dispatch(_ msg: ClientMsg) async {
        // Tenancy plan §7.1, table A: a guest's message meets its guest verdict before any arm
        // below runs (so a refused `subscribe` records no subscription and a refused
        // `fetchTranscript` is never deferred), and before any scope or kind check, which a guest
        // pinned at `control` that declares `mac` would pass.
        if peerIsGuest {
            switch await guestVerdict(for: msg) {
            case .serve:
                break
            case .refuse(let verb, let reason, let answers, let logs):
                if logs { noteGuestRefusal(verb: verb, reason: reason) }
                for answer in answers { send(answer) }
                return
            case .dropCredentialRecords(let count):
                GuestServingPolicy.logDroppedRecords(count, deviceID: deviceID)  // G9
                return
            }
        }
        switch msg {
        case .hello:
            break  // already handled; ignore duplicates
        case .ping:
            send(.pong)
        case .listSessions:
            // The viewer's chat list: answered at once whatever the backlog (see the outbound
            // backpressure notes); only the host's own fan-out copies wait for it to drain. A
            // guest's passes the guest filter (visible sessions only).
            sendSnapshot(
                .sessionList,
                .sessionList(await sessionListForPeer(await bridge.sessionSummaries())),
                immediate: true)
        case .subscribe(let sub):
            subscriptions[sub.sessionID] = sub.verbosity
            if let snapshot = await bridge.snapshot(
                sub.sessionID,
                sinceSeq: sub.sinceSeq,
                includeDescendantApprovals: clientServesTreeApprovals)
            {
                send(.snapshot(snapshot))
            } else {
                send(.error(WireError(code: .unknownSession, message: "no such session", sessionID: sub.sessionID)))
            }
        case .unsubscribe(let id):
            subscriptions[id] = nil
        case .approvalRespond(let id, let decision):
            guard grantedScope >= .approve else {
                send(.error(WireError(code: .unauthorized, message: "scope too low"))); return
            }
            let responder = await responderLabel()
            if clientServesTreeApprovals {
                await guardedCall {
                    try await self.bridge.resolveOwnedApproval(id, decision, by: responder)
                }
            } else {
                await guardedCall {
                    try await self.bridge.respondToApproval(id, decision, by: responder)
                }
            }
        case .sendInput(let id, let input):
            guard grantedScope >= .approve else {
                send(.error(WireError(code: .unauthorized, message: "scope too low", sessionID: id))); return
            }
            await guardedCall(sessionID: id) { try await self.bridge.sendInput(id, input) }
        case .interrupt(let id, let reason):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.interrupt(id, reason: reason) }
        case .skipToolCall(let id, let toolCallID):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) {
                try await self.bridge.skipToolCall(id, toolCallID: toolCallID)
            }
        case .revert(let id, let toSeq):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.revert(id, toSeq: toSeq) }
        case .stopBackgroundWatches(let id):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.stopBackgroundWatches(id) }
        case .releaseLocks(let id):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.releaseLocks(id) }
        case .appRequest(let namespace, let body):
            guard requireControl(nil) else { return }
            guard clientRoutesAppMessages else {
                send(.error(WireError(code: .unsupported, message: "app messages not negotiated")))
                return
            }
            guard SyncAppMessage.isValidNamespace(namespace) else {
                send(.error(WireError(code: .malformed, message: "invalid app-message namespace")))
                return
            }
            await guardedCall {
                try await self.bridge.handleAppRequest(
                    SyncAppMessage(namespace: namespace, body: body),
                    from: self.appMessagePeer)
            }
        case .viewOpen(let open):
            // View scope is the floor; a producer that needs more refuses with `forbidden`.
            guard let liveViews = requireLiveViews() else { return }
            liveViews.open(open)
        case .viewUpdate(let update):
            requireLiveViews()?.update(update)
        case .viewInput(let input):
            // Scope is checked by the mux, which answers on the view rather than the connection.
            requireLiveViews()?.input(input)
        case .viewAck(let ack):
            requireLiveViews()?.ack(ack)
        case .viewClose(let close):
            requireLiveViews()?.close(close)
        // Live lanes (HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.1). A relay connection never carries
        // lane frames, the proactive-mirror rule: the verb is dropped without an answer. A session
        // lane needs control scope; who may follow which subject is the bridge's call.
        case .laneFollow(let request):
            guard transport != .relay else { return }
            if case .session = request.subject, grantedScope < .control {
                if !request.stop {
                    send(.laneFrame(LaneFrame(
                        subject: request.subject, epoch: 0, frameSeq: 0,
                        end: LaneEnd(reason: .notDesignated))))
                }
                return
            }
            let peer = SyncLanePeer(deviceID: deviceID, grantedScope: grantedScope)
            await bridge.laneFollow(request, from: peer) { [weak self] frame in
                guard let self, !(await self.closed) else { return false }
                // Back-pressure: the lane's outbox calls this sink one frame at a time, so a
                // frame held here holds every later one, and the lane resumes where it paused.
                // An end frame never waits: it is tiny, and a refusal is sent from the message
                // loop. A header-only frame (a keepalive) never waits either: held behind another
                // lane's reset burst it left every quiet lane of this connection without a sign
                // of life for its stall allowance, and each re-attached (the 1035 soak's five
                // lanes every 12 minutes).
                if frame.end == nil, !frame.isHeaderOnly,
                    !(await self.waitForOutboundCapacity())
                {
                    return false
                }
                // A frame refused (over the frame cap) is a failed delivery, never skipped
                // silently: the lane would advance past a frame its follower never got.
                return await self.sendIfLive(.laneFrame(frame))
            }
        case .laneAck(let ack):
            guard transport != .relay else { return }
            await bridge.laneAck(
                ack, from: SyncLanePeer(deviceID: deviceID, grantedScope: grantedScope))
        case .laneRoleSwitch(let roleSwitch):
            // B9 W4: a follower's in-place mirror <-> standby switch. Never over the relay, and a
            // session lane needs control scope, as for `laneFollow`; nothing is answered.
            guard transport != .relay, grantedScope >= .control else { return }
            await bridge.laneRoleSwitch(
                roleSwitch, from: SyncLanePeer(deviceID: deviceID, grantedScope: grantedScope))
        // Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3). Guests never get here
        // (`guestVerdict`); `SyncHost` decides whether this node bridges at all.
        case .bridgeOffer(let offer):
            await host?.handleBridgeOffer(offer, from: self, deviceID: deviceID)
        case .bridgeOpen(let open):
            await host?.handleBridgeOpen(open, from: self, deviceID: deviceID)
        case .bridgeData(let data):
            await host?.handleBridgeData(data, from: self)
        case .bridgeClose(let close):
            await host?.handleBridgeClose(close, from: self)
        case .resolveProcessStall(let id, let stallID, let kill):
            // A remote surface resolved a "host command looks hung" alert — Kill (tear down the
            // command's process tree) or Keep-waiting (dismiss). Control scope, matching the Mac's
            // own in-transcript buttons. Gated client-side on `canResolveProcessStall`.
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) {
                try await self.bridge.resolveProcessStall(id, stallID: stallID, kill: kill)
            }
        case .listDashboard:
            sendSnapshot(
                .dashboard, .dashboard(await dashboardForPeer(await bridge.dashboardSnapshot())))
        case .listPeers:
            // Read-only mesh presence (scope ≥ view). Gated client-side on
            // `WireCapabilities.canListPeers`; a client that predates the flag never sends it.
            // A member that does not enforce the guest rules (a phone, a 1042 Mac) is told of no
            // guest (tenancy plan §7.1, critic; G12): its transfer picker would offer one.
            send(.peerList(await peerListForPeer(await bridge.peerSummaries())))
        case .addressUpdate(let addresses):
            // The authenticated device refreshing where *it* can be dialed (mesh P4). Only
            // its own record changes, so no extra scope beyond authentication is needed.
            // Gated client-side on `WireCapabilities.canUpdateAddresses`.
            if var device = await store.device(deviceID) {
                // Merge per-field: an `addressUpdate` that only refreshes the LAN port (the common
                // case — it rebinds constantly) must not erase the peer's tailnet IP / relay room.
                device.addresses = device.addresses?.merged(with: addresses) ?? addresses
                device.lastSeenAt = Date()
                await store.upsert(device)
                await bridge.meshPeersChanged()
            }
        case .meshRoster(let push):
            // The authenticated peer pushed its view of the group (mesh "join"). Merge it —
            // auto-pinning mac members it introduced and applying revocations. The peer only
            // sends this when we advertised `canSyncRoster`; a forged member can't survive the
            // merge's hostID↔key integrity check.
            await bridge.mergeMeshRoster(push, from: deviceID)
        // Session transfer (mesh P5). The source drives the transfer as our client. Gated on
        // `.control` scope + a mac peer (a phone must never move a session); the source only
        // sends these when we advertised `canReceiveSessionTransfer`.
        case .transferOffer(let offer):
            guard requireTransferPeer() else { return }
            for reply in await bridge.receiveTransferOffer(offer, from: deviceID) { send(reply) }
        case .transferChunk(let chunk):
            guard requireTransferPeer() else { return }
            for reply in await bridge.receiveTransferChunk(chunk) { send(reply) }
        case .transferCommit(let id):
            guard requireTransferPeer() else { return }
            for reply in await bridge.receiveTransferCommit(id) { send(reply) }
        case .transferCancel(let id):
            guard requireTransferPeer() else { return }
            await bridge.receiveTransferCancel(id)
        case .requestSessionTransfer(let id, let destinationDeviceID):
            // A peer asking us to move a session *we* own to a third device (possibly itself).
            // Same gate as receiving a transfer — control scope + a session-owning peer — because
            // it moves a session just as decisively; the transfer itself still runs from here.
            guard requireTransferPeer(), requireControl(id) else { return }
            // Off the message loop: the move packages and streams a whole session, which would
            // otherwise stall every other verb (and our pings) on this connection for its duration.
            // The reply still rides the pump, so the requester hears about a failure either way.
            Task { [weak self] in
                guard let self else { return }
                await self.guardedCall(sessionID: id) {
                    try await self.bridge.transferSession(id, to: destinationDeviceID)
                }
            }
        case .fetchDiff(let id):
            // Read-only (every scope may read diffs — DeviceScope.view's charter).
            if let diff = await bridge.sessionDiff(id) {
                send(.sessionDiff(diff))
            } else {
                send(.error(WireError(code: .unknownSession, message: Self.noDiffMessage, sessionID: id)))
            }
        case .fetchTranscript(let req):
            // Read-only full-transcript sync (scope ≥ view, like `fetchDiff`; a phone fetches
            // from its host, a mirror-holding peer serves at view — so NOT the `.control`+mac
            // transfer gate). Gated client-side on `WireCapabilities.canSyncTranscripts`. Served
            // from a live controller OR any on-disk transcript we hold (owned or mirrored), so a
            // non-host peer can answer too. Streamed as ordered batches then a terminal marker.
            // Behind a fetch that back-pressure moved off the message loop, it waits its turn.
            if transcriptFetchTask != nil {
                deferTranscript(.request(req))
            } else {
                await serveTranscriptFetch(req)
            }
        case .fetchHydrangeaHeads(let req):
            // Hydrangea replication (HYDRANGEA_SHARDING §8.1-8.2). Read-only, scope ≥ view like
            // `fetchTranscript`: heads are IDs/seqs, blobs below are ciphertext — nothing a
            // viewer-scope peer couldn't already learn. Gated client-side on `canServeHydrangea`.
            guard req.formatVersion <= HydrangeaFormat.version else {
                send(.hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                    requestID: req.requestID, id: nil, reason: .unsupportedFormat)))
                return
            }
            let heads = await bridge.hydrangeaHeads(projectUUID: req.projectUUID)
            // §7.1: applied-pin proof rides the heads reply, and it is produced *here* — at the
            // reply seam — rather than cached anywhere upstream, because the whole claim it makes
            // is "these objects are present on this device right now". The bridge re-probes Git
            // for each entry; an empty answer encodes to the legacy reply byte-for-byte.
            let appliedPins = await bridge.hydrangeaAppliedProjectPins(
                projectUUID: req.projectUUID)
            // A digesting client names the projects it already holds by digest; those whose heads
            // hash the same here (in the exact form it would be sent) are marked unchanged and
            // left out. Applied pins are probed fresh above and ride every reply regardless.
            let delta = Self.hydrangeaHeadsAfterDigests(
                hydrangeaHeadsForClient(heads).map(boundedRetention),
                digests: clientDigestsHydrangeaHeads ? req.projectDigests : nil)
            sendHydrangeaHeads(
                HydrangeaHeadsReply(
                    requestID: req.requestID,
                    heads: delta.heads,
                    appliedProjectPins: appliedPins,
                    unchangedProjects: delta.unchanged),
                projectUUID: req.projectUUID)
        case .fetchHydrangeaManifests(let req):
            await serveHydrangeaManifestFetch(req)
        case .fetchHydrangeaShards(let req):
            await serveHydrangeaShardFetch(req)
        case .hydrangeaShardAck(let ack):
            // §8.3 window: acked frames free window slots; pump the request's queue.
            if var state = hydrangeaShardQueues[ack.requestID] {
                state.unacked = max(0, state.unacked - ack.ids.count)
                hydrangeaShardQueues[ack.requestID] = state
                await pumpHydrangeaShards(ack.requestID)
            }
        case .hydrangeaLockAcquire(let req):
            // Lock arbitration (HYDRANGEA_SHARDING §17.5). Mutating — control scope, like the
            // other verbs that drive edits. The acquire legitimately parks for as long as
            // contention lasts (LOCKING §4.2), so it runs off the message loop; an interim
            // `queued` decision tells the requester its waiter is parked.
            guard requireControl() else { return }
            guard req.formatVersion <= HydrangeaFormat.version else {
                send(.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                    requestID: req.requestID, projectUUID: req.projectUUID,
                    domainRef: req.domainRef, sessionID: req.sessionID, outcome: .cancelled)))
                return
            }
            let requesterID = deviceID
            if await bridge.hydrangeaLockWouldBlock(req, from: requesterID) {
                send(.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                    requestID: req.requestID, projectUUID: req.projectUUID,
                    domainRef: req.domainRef, sessionID: req.sessionID, outcome: .queued)))
            }
            Task { [weak self, bridge] in
                let outcome = await bridge.hydrangeaLockAcquire(req, from: requesterID)
                await self?.send(.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                    requestID: req.requestID, projectUUID: req.projectUUID,
                    domainRef: req.domainRef, sessionID: req.sessionID, outcome: outcome)))
            }
        case .hydrangeaLockRelease(let req):
            guard requireControl() else { return }
            // Same format gate as `hydrangeaLockAcquire`: a frame from a newer peer may carry
            // semantics this build doesn't implement, and acting on half-understood release
            // instructions frees files. Drop it — the lock stays held (fail closed).
            guard req.formatVersion <= HydrangeaFormat.version else {
                send(.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                    requestID: req.requestID, projectUUID: req.projectUUID,
                    domainRef: req.domainRef, sessionID: req.sessionID, outcome: .refused)))
                return
            }
            let released = await bridge.hydrangeaLockRelease(req, from: deviceID)
            send(.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: req.requestID, projectUUID: req.projectUUID,
                domainRef: req.domainRef, sessionID: req.sessionID,
                outcome: released ? .released : .refused)))
        case .hydrangeaLockTryAcquire(let req):
            // The batched, non-waiting lock request (OPT-1.5). Mutating, so control scope like the
            // other lock verbs. It never parks, but the authority's answer waits for the ledger
            // record of what it granted, so it runs off the message loop in its own task. Exactly
            // one decision per request, and a refusal always names nothing taken.
            guard requireControl() else { return }
            func refusal(_ why: HydrangeaLockTryDecision.Refusal) -> HostMsg {
                .hydrangeaLockTryDecision(HydrangeaLockTryDecision(
                    requestID: req.requestID, projectUUID: req.projectUUID,
                    domainRef: req.domainRef, sessionID: req.sessionID,
                    granted: [], denied: [], refusal: why))
            }
            // Same format gate as `hydrangeaLockAcquire`: half-understood semantics grant nothing.
            guard req.formatVersion <= HydrangeaFormat.version else {
                send(refusal(.notPermitted))
                return
            }
            guard req.paths.count <= HydrangeaLockTryLimits.maxPaths else {
                send(refusal(.tooManyPaths))
                return
            }
            let requesterID = deviceID
            Task { [weak self, bridge] in
                let decision = await bridge.hydrangeaLockTryAcquire(req, from: requesterID)
                await self?.send(.hydrangeaLockTryDecision(decision))
            }
        case .startChat(let request):
            guard requireControl() else { return }
            if let requestID = request.requestID {
                // Mesh dispatch: the requester needs a definitive, correlated outcome to drive
                // its fallback chain — and idempotency per requestID (a retried request acks
                // the existing session) is what makes timeout-retry double-start-proof.
                // `deviceID` is this connection's authenticated identity. The payload's
                // `hydrangeaOriginDeviceID` is the sender's own claim about where the work came
                // from and is not interchangeable with it.
                send(.chatStarted(await bridge.startChatAcknowledged(
                    request, requestID: requestID, from: deviceID)))
            } else if wireDialect == .v1 {
                // The v1-only legacy arm: this verb once carried the phone's remote-control start
                // too, told apart from dispatch only by the missing id, and answered with nothing.
                // v2 splits them (§7.2), so a nil id here means "an old peer's remote start".
                await guardedCall { try await self.bridge.startChat(request) }
            } else {
                // v2 requires the id on this verb — the peer's encoder should have refused to
                // build this frame, so say so rather than guessing which feature was meant.
                send(.error(WireError(
                    code: .malformed,
                    message: "startChat requires a requestID on this protocol version; "
                        + "use startChatDirect to start a chat here")))
            }
        case .startChatDirect(let request):
            guard requireControl() else { return }
            // Remote control, not dispatch: the client is starting a chat on a host it already
            // drives, so the "Accept Hydrangea-dispatched chats" gate doesn't apply — but the
            // outcome still comes back correlated so the composer can render it.
            guard let requestID = request.requestID else {
                send(.error(WireError(
                    code: .malformed, message: "startChatDirect requires a requestID")))
                return
            }
            send(.chatStarted(await bridge.startChatDirect(
                request, requestID: requestID, from: deviceID)))
        case .captureTodo(let request):
            guard requireControl() else { return }
            await guardedCall { try await self.bridge.captureTodo(request) }
        case .dispatchTodo(let todo, let project):
            guard requireControl() else { return }
            await guardedCall { try await self.bridge.dispatchTodo(todo, in: project) }
        case .setTodoStatus(let todo, let status):
            guard requireControl() else { return }
            await guardedCall { try await self.bridge.remoteSetTodoStatus(todo, status) }
        case .deleteTodo(let todo):
            guard requireControl() else { return }
            await guardedCall { try await self.bridge.remoteDeleteTodo(todo) }
        case .renameSession(let id, let title):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.renameSession(id, to: title) }
        case .setFavorite(let id, let flag):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setFavorite(id, flag) }
        case .setArchived(let id, let flag):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setArchived(id, flag) }
        case .markSessionDone(let id):
            // The remote surface's "Mark Done" — the same declaration the Mac sidebar's makes, so
            // the host finalizes it identically (an autoship-armed chat ships). Gated client-side
            // on `WireCapabilities.canMarkSessionDone`.
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.markSessionDoneRemote(id) }
        case .deleteSession(let id):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.deleteSessionRemote(id) }
        case .integrate(let id, let mode):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.integrate(id, mode) }
        case .discard(let id):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.discard(id) }
        case .setSessionModel(let id, let model):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setSessionModel(id, model) }
        case .setSessionEffort(let id, let effort):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setSessionEffort(id, effort) }
        case .setSessionIntelligence(let id, let level):
            // Same authority as setting the model/effort by hand — this *is* setting them, with
            // the host choosing the pair from the stop the remote named.
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) {
                try await self.bridge.setSessionIntelligence(id, level: level)
            }
        case .previewIntelligence(let request):
            // Read-only, but only the composer of a control-scope device can use the answer, and
            // it discloses the host's provider and quota posture. Refused as a correlated answer
            // so the asking rail stops waiting instead of keeping its skeleton up.
            guard grantedScope >= .control else {
                send(.intelligencePreview(WireIntelligencePreview(
                    requestID: request.requestID, purpose: nil, routes: [],
                    error: "control scope required")))
                return
            }
            // Off the message loop: with the cloud classification lane on, classifying a draft can
            // take seconds, and the next keystroke's request (or an approval) must not wait on it.
            Task { [weak self] in
                guard let self else { return }
                let preview = await self.bridge.previewIntelligence(request)
                await self.send(.intelligencePreview(preview))
            }
        case .setSessionAuto(let id, let flag):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setSessionAuto(id, flag) }
        case .setSessionAutoShip(let id, let flag):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setSessionAutoShip(id, flag) }
        case .setSessionShipBranch(let id, let branch):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.setSessionShipBranch(id, branch) }
        case .cancelQueuedMessage(let id, let messageID):
            guard requireControl(id) else { return }
            await guardedCall(sessionID: id) { try await self.bridge.cancelQueuedMessage(id, messageID) }
        case .requestPairingCode:
            // "Add a device to this mesh" relayed from a phone: open a pairing window here and
            // hand back the join code. Control scope — minting a code lets a new device join the
            // group, the same authority a phone's control actions carry. Gated client-side on
            // `WireCapabilities.canMintPairingCode`. A *Mac* joining via the returned code still
            // hits the accepting-Mac confirm (`approveMacPairing`) on this host's own screen; a
            // phone joins via pure TOFU, so the relay flow completes hands-free for phones.
            guard requireControl() else { return }
            send(.pairingCode(await bridge.mintPairingCode()))
        case .cancelPairingCode:
            // The relaying phone dismissed its sheet — tear down the one-time secret so it doesn't
            // stay armed. Same gating as `requestPairingCode`.
            guard requireControl() else { return }
            await bridge.cancelPairingCode()
        case .respondMacPair(let deviceID, let approve, let requestID):
            // The relaying phone answered a forwarded Mac-pair confirm. Control scope — approving a
            // Mac join grants it control of this host. First responder wins; the host ignores a
            // stale/mismatched request ID and fails legacy nil IDs closed.
            guard requireControl() else { return }
            await bridge.respondToMacPairing(
                deviceID: deviceID, requestID: requestID, approve: approve)
        case .registerLiveActivity(let token, _):
            // Read-only (scope ≥ view): it only lets the host push the same aggregate glance the
            // phone already renders, keeping the lock screen fresh while the phone is backgrounded
            // (UX_IOS §5.3). The activity id rides along for forward use; the host keys by device.
            await host?.registerLiveActivity(deviceID: deviceID, token: token)
        case .endLiveActivity:
            await host?.endLiveActivity(deviceID: deviceID)
        case .registerPushToStartToken(let token):
            // Read-only, like `registerLiveActivity`: it only lets the host *create* the same
            // aggregate glance the phone already renders — over APNs when work starts while the app
            // is closed, so it appears without the user opening the app first (UX_IOS §5.3).
            await host?.registerPushToStartToken(deviceID: deviceID, token: token)
        case .setForeground(let foreground):
            // Read-only: tells the host whether the app is foreground (creating its own Live Activity
            // over the socket) or backgrounded (needs the host to push-to-start it). Steers only the
            // glance path (UX_IOS §5.3); the host keys it by device.
            await host?.setDeviceForeground(deviceID: deviceID, foreground: foreground)
        case .intelligenceResult(let result):
            // Answer to a delegated intelligence call (runner §5). Only a host that advertised
            // `canDelegateIntelligence` ever solicits these; the bridge correlates by request id
            // and drops stale/unknown ids, so no extra scope gate — the result only feeds soft-AI
            // summaries/classification. Defaulted no-op on a Mac host.
            await bridge.receiveIntelligenceResult(result, from: deviceID)
        case .credentialManifest(let manifest):
            // Credential-mesh metadata (runner §6): descriptors + refresh leases, never secret
            // bytes. Approve scope — the same trust that lets a device answer approvals lets it
            // tell the host what credentials it could provide. Defaulted no-op on a Mac host.
            guard grantedScope >= .approve else {
                send(.error(WireError(code: .unauthorized, message: "scope too low"))); return
            }
            await bridge.receiveCredentialManifest(manifest, from: deviceID)
        case .credentialProvision(let envelope):
            // Sealed credential delivery (runner §6). The host can only open boxes sealed to its
            // own sealing key, so a stray envelope is inert; approve scope keeps view-only devices
            // from pushing credentials at all. Defaulted no-op on a Mac host.
            guard grantedScope >= .approve else {
                send(.error(WireError(code: .unauthorized, message: "scope too low"))); return
            }
            await bridge.receiveCredentialProvision(envelope, from: deviceID)
        case .credentialRevoke(let tombstones):
            // Mesh-wide credential deletion. Control scope — deleting the credential every
            // member runs agents with is the same trust tier as rotating it (`agentLoginBegin`).
            // Gated client-side on `canRevokeCredentials`. The bridge clears local copies,
            // records the tombstones, and fans them out; a replay is a no-op there.
            guard requireControl() else { return }
            await bridge.receiveCredentialRevocation(tombstones, from: deviceID)
        case .createProject(let request):
            // Clone-and-register (CLOUD_RUNTIME §4.3) — how a device seeds work onto a fresh
            // runner. Gated client-side on `WireCapabilities.canCreateProjects`; a control action
            // like `startChat`. The outcome — success or failure — answers as `projectCreated`
            // correlated by the request's id, so the asking UI can settle its sheet; the project
            // row itself reaches every client through the dashboard broadcast.
            // A request carrying `materialize` reproduces pinned Hydrangea content from named
            // source devices rather than cloning a URL, so the bridge is handed this connection's
            // authenticated identity and the payload is never allowed to name the source itself.
            guard requireControl() else { return }
            do {
                send(.projectCreated(try await bridge.createProject(request, from: deviceID)))
            } catch {
                let message = (error as? WireError)?.message ?? "\(error)"
                send(.projectCreated(WireProjectCreated(requestID: request.requestID, error: message)))
            }
        case .castSubscribe(let sub):
            // Read-only cast feed opt-in (mesh casting; scope ≥ view like `fetchDiff`, with
            // per-channel minimums on top). Gated client-side on `WireCapabilities.canCast`.
            // Serves the catch-up pass, then live casts flow through `deliver`.
            await serveCastSubscribe(sub)
        case .composerTyping(let typing):
            // Live composer streaming: the device reports its draft and this host republishes
            // it on the `composer.typing` cast channel, stamped with the authenticated sender's
            // identity (a client can't cast — its host is the relay). Approve scope: the same
            // trust that lets the device send input lets it stream a draft. Gated client-side on
            // `WireCapabilities.canStreamComposer`.
            guard grantedScope >= .approve else {
                send(.error(WireError(
                    code: .unauthorized, message: "scope too low", sessionID: typing.sessionID)))
                return
            }
            await bridge.receiveComposerTyping(typing, from: deviceID)
        case .updateSettings(let settings):
            // Account-level settings today govern how *approvals* behave (resolve a lock-screen
            // Allow/Deny over the Nucleic Edge), so a device trusted to answer approvals is trusted
            // to opt into answering them over the relay — approve scope, matching `approvalRespond`.
            // The host persists, enforces (forces the relay method on), and re-broadcasts the
            // authoritative value as `HostMsg.settings`. Gated client-side on `canSyncSettings`.
            guard grantedScope >= .approve else {
                send(.error(WireError(code: .unauthorized, message: "scope too low"))); return
            }
            await bridge.updateSyncedSettings(settings)
        case .directOffer(let offer):
            // Direct-path upgrade (SYNC §3.3). Read-only in effect — it changes which wire
            // carries the frames, not any host state — so no scope gate beyond authentication.
            // Gated client-side on `canDirectConnect`; both-ways gate + armed mux checked here.
            guard clientDirectConnects, muxChannel != nil else {
                send(.directDecline("direct upgrade unavailable on this connection")); return
            }
            await host?.handleDirectOffer(offer, from: self, deviceID: deviceID)
        case .directSelect(let selected):
            guard clientDirectConnects, muxChannel != nil else {
                send(.directDecline("direct upgrade unavailable on this connection")); return
            }
            await host?.handleDirectSelect(selected, from: self)
        case .agentLoginBegin(let request):
            // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md). Control scope — a sign-in
            // rotates the mesh-wide credential every member runs agents with, the same trust
            // tier as the other control verbs. Gated client-side on `canBrokerAgentLogin`.
            // The bridge kicks the flow off in its own task and returns promptly: the flow
            // blocks for minutes awaiting the browser round-trip, whose `agentLoginCallback`
            // arrives on THIS serial loop — awaiting it here would deadlock the attempt.
            guard requireControl() else { return }
            await bridge.beginAgentLogin(request, from: deviceID) { [weak self] msg in
                await self?.sendIfLive(msg)
            }
        case .agentLoginCallback(let callback):
            // The captured redirect for an attempt this connection began. No extra gate beyond
            // control: the code is single-use, worthless without the host-held PKCE verifier,
            // and stale/unknown requestIDs are dropped by the coordinator.
            guard requireControl() else { return }
            await bridge.deliverAgentLoginCallback(callback)
        case .agentLoginCancel(let requestID):
            guard requireControl() else { return }
            await bridge.cancelAgentLogin(requestID: requestID)
        }
    }

    /// Send one host message if the connection is still authenticated — the async-closure
    /// variant of `send` handed to long-running bridge flows (remote agent sign-in), so a
    /// challenge/result races a teardown safely instead of writing into a closed session.
    /// Returns whether the frame went out (false: no session, shed, or over the frame cap).
    @discardableResult
    func sendIfLive(_ msg: HostMsg) -> Bool {
        guard session != nil else { return false }
        return sendChecked(msg) == .sent
    }

    // MARK: - Direct-path replies (called by SyncHost's DirectHostUpgrader)

    func deliverDirectAnswer(_ offer: DirectPunchOffer) {
        guard session != nil else { return }
        send(.directAnswer(offer))
    }

    func deliverDirectGo() {
        guard session != nil else { return }
        send(.directGo)
    }

    func deliverDirectDecline(_ reason: String) {
        guard session != nil else { return }
        send(.directDecline(reason))
    }

    /// Bridged direct (plan §3): a bridge reply or downstream bytes for this connection's client,
    /// sent by `SyncHost`'s bridge coordinator. In call order, like every `send`.
    func deliverBridge(_ msg: HostMsg) {
        guard session != nil else { return }
        send(msg)
    }

    /// Bytes this connection has queued but not yet written (the bridge's overflow check).
    nonisolated var bridgeBacklogBytes: Int { connection.outboundBacklogBytes ?? 0 }

    /// Gate a control-scope action; emits an `unauthorized` error and returns false if denied.
    private func requireControl(_ sessionID: SessionID? = nil) -> Bool {
        guard grantedScope >= .control else {
            send(.error(WireError(code: .unauthorized, message: "control scope required", sessionID: sessionID)))
            return false
        }
        return true
    }

    /// Gate a session-transfer verb: `.control` scope AND a mac peer (a session can only be
    /// owned/received by a Mac). Emits an `unauthorized` error and returns false if denied.
    private func requireTransferPeer() -> Bool {
        guard grantedScope >= .control, peerKind.canOwnSessions else {
            send(.error(WireError(code: .unauthorized, message: "session transfer requires a control-scope mac peer")))
            return false
        }
        return true
    }

    private func guardedCall(sessionID: SessionID? = nil, _ body: () async throws -> Void) async {
        do { try await body() }
        catch let wire as WireError { send(.error(wire)) }
        catch { send(.error(WireError(code: .backpressure, message: "\(error)", sessionID: sessionID))) }
    }

    // MARK: - Hydrangea shard replication serving (HYDRANGEA_SHARDING §8.1, §8.3)

    private func isWriterDiscriminated(_ key: HydrangeaStreamKey) -> Bool {
        key.sessionID == nil && (key.stream == .history || key.stream == .worktreeSnapshot)
    }

    private func hydrangeaHeadsForClient(_ heads: [HydrangeaHead]) -> [HydrangeaHead] {
        // C3 §3.3: the one seam every heads reply and push goes through drops `trace` heads for a
        // client that cannot decode them, before any other projection.
        let heads = HydrangeaTraceHeads.visible(
            heads, peerServesTrace: clientServesHydrangeaTrace)
        guard !clientReadsHydrangeaWriterHeads else { return heads }
        return heads.compactMap { head in
            if isWriterDiscriminated(head.key) {
                // The spec's "omit it unless the reader-owned lane is uniquely proven" is satisfied
                // by this one filter, not by a second count. `heads` is a canonical local-store
                // snapshot, which holds at most one head per `(streamKey, writerDeviceID)` and only
                // ever names a writer the manifest proved — so once the writer is pinned to
                // `deviceID` the lane is unique and proven by construction. The count that used to
                // stand here re-derived that same one-per-writer fact from the same array and could
                // not return anything but 1, so it read as a guard while guarding nothing.
                //
                // What the invariant actually rests on is the *input*: pass peer inventory or a
                // merged multi-device view here and both halves fail at once, silently. Only hand
                // this the local store's own snapshot.
                //
                // A sibling lane with an unnamed writer is deliberately not disqualifying. It cannot
                // be the reader's own lane (the reader's is named, right here), and withholding on
                // its account would strand a legacy client's own history behind a third party's
                // un-upgraded write.
                guard head.ownerDeviceID == deviceID else { return nil }
            }
            return HydrangeaHead(
                key: head.key, manifestID: head.manifestID,
                ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                keyMissing: head.keyMissing, retention: head.retention)
        }
    }

    /// The heads a page may carry, encoded: under 1 MiB with room for the reply's envelope, the
    /// page fields, the applied pins on the last page and the AEAD tag.
    static let hydrangeaHeadsPageBudget = 1024 * 1024 - 64 * 1024

    /// Answer a heads fetch. A paging client gets a snapshot over `hydrangeaHeadsPageBudget` as
    /// ordered pages under one requestID, each waiting for outbound capacity, off the message loop
    /// so pings and other requests keep being served; a page over the cap (one head that large)
    /// ends the stream with `hydrangeaManifestUnavailable` (no id), which that client settles nil.
    /// So does a snapshot spanning more pages or bytes than the client assembles
    /// (`exceedsHydrangeaHeadsBound`), refused before any page goes out.
    ///
    /// A client that cannot page gets the one reply, or, when that is over the frame cap, an
    /// EMPTY reply under its requestID. Build 1025 peers and a phone client ignore an id-less
    /// `hydrangeaManifestUnavailable`, so their fetch would never settle, and the coordinator
    /// lane awaiting it (no deadline, never cancelled) would wedge every later reconcile and its
    /// own shutdown. Empty settles the fetch as "this holder reports nothing", which never counts
    /// the host as a holder. Never a partial snapshot: a truncated one reads as heads gone.
    func sendHydrangeaHeads(_ reply: HydrangeaHeadsReply, projectUUID: UUID?) {
        // A newer fetch for the same scope supersedes a stream still paging an older one: the
        // client asking again has stopped waiting for it.
        supersedeHydrangeaHeadsPaging(projectUUID: projectUUID)
        guard clientPagesHydrangeaHeads else {
            if sendChecked(.hydrangeaHeads(reply)) == .refusedOverCap {
                send(.hydrangeaHeads(HydrangeaHeadsReply(requestID: reply.requestID, heads: [])))
                noteHeadsNeedPaging(headCount: reply.heads.count)
            }
            return
        }
        // The common case, a snapshot that fits one page, goes out as it is without being cut.
        let whole = (try? encodeTally.encode(reply, wireDialect: wireDialect, options: []).count)
            ?? .max
        // Each head's encoded size, taken once and shared by the page split and the bound check
        // below (only a snapshot that needs cutting gets here).
        var headSizes: [Int?] = []
        let pages: [HydrangeaHeadsReply]
        if whole <= Self.hydrangeaHeadsPageBudget {
            pages = [reply]
        } else {
            headSizes = reply.heads.map {
                try? encodeTally.encode($0, wireDialect: wireDialect, options: []).count
            }
            pages = Self.hydrangeaHeadsPages(
                reply, budget: Self.hydrangeaHeadsPageBudget, wireDialect: wireDialect,
                headSizes: headSizes, tally: encodeTally)
        }
        guard pages.count > 1 else {
            if sendChecked(.hydrangeaHeads(reply)) == .refusedOverCap {
                refuseHydrangeaHeads(reply.requestID)
            }
            return
        }
        // The client drops a fetch past its assembly bound (and would settle it nil), so stop
        // before streaming pages it will discard: refuse at once, as a page over the cap does.
        if Self.exceedsHydrangeaHeadsBound(
            pages, headSizes: headSizes, wireDialect: wireDialect,
            maxPages: hydrangeaHeadsBound.pages, maxBytes: hydrangeaHeadsBound.bytes,
            tally: encodeTally)
        {
            noteHeadsOverBound(pageCount: pages.count)
            refuseHydrangeaHeads(reply.requestID)
            return
        }
        let task = Task<Void, Never> { [weak self] in
            await self?.streamHydrangeaHeadsPages(pages, projectUUID: projectUUID)
        }
        hydrangeaHeadsPaging[projectUUID] = (reply.requestID, task)
    }

    /// The heads stream paging for each fetch scope (a project, or nil for every project), at most
    /// one per scope on this connection. `close()` cancels them all.
    private var hydrangeaHeadsPaging: [UUID?: (requestID: String, task: Task<Void, Never>)] = [:]

    /// The requestIDs of the heads streams still paging. Read by tests.
    var hydrangeaHeadsPagingRequestIDs: [String] {
        hydrangeaHeadsPaging.values.map(\.requestID).sorted()
    }

    private func supersedeHydrangeaHeadsPaging(projectUUID: UUID?) {
        guard let paging = hydrangeaHeadsPaging.removeValue(forKey: projectUUID) else { return }
        paging.task.cancel()
        // Settles the older fetch on a client still holding its pages; one that already gave up
        // on it ignores an unknown requestID.
        refuseHydrangeaHeads(paging.requestID)
    }

    private func streamHydrangeaHeadsPages(
        _ pages: [HydrangeaHeadsReply], projectUUID: UUID?
    ) async {
        defer {
            if hydrangeaHeadsPaging[projectUUID]?.requestID == pages.first?.requestID {
                hydrangeaHeadsPaging[projectUUID] = nil
            }
        }
        for (index, page) in pages.enumerated() {
            // Between pages, let the message loop and other connections in.
            if index > 0 { await Task.yield() }
            guard !Task.isCancelled, !closed, await waitForOutboundCapacity(), !Task.isCancelled
            else { return }
            switch sendChecked(.hydrangeaHeads(page)) {
            case .sent: continue
            case .notSent: return
            case .refusedOverCap:
                // One page over the cap (a single head that large): the client drops the pages
                // it holds for this request on the refusal.
                refuseHydrangeaHeads(page.requestID)
                return
            }
        }
    }

    /// When this connection last logged that its client cannot page heads. The connection is kept
    /// (its fetch now settles), so one connection spans the peer's stay and this limits per peer.
    private var headsNeedPagingNoticeAt: ContinuousClock.Instant?
    static let headsNeedPagingNoticeInterval: Duration = .seconds(600)
    /// The last such line. Read by tests.
    private(set) var lastHeadsNeedPagingLine: String?

    private func noteHeadsNeedPaging(headCount: Int) {
        let now = ContinuousClock.now
        if let last = headsNeedPagingNoticeAt,
            last.duration(to: now) < Self.headsNeedPagingNoticeInterval
        { return }
        headsNeedPagingNoticeAt = now
        let line = "\(logPeer) cannot page heads (no canPageHydrangeaHeads): its \(headCount)-head "
            + "snapshot is over the \(WireFraming.maxFrameSize)-byte frame cap, answered with an "
            + "empty heads reply; the peer needs an update to receive heads from this host"
        lastHeadsNeedPagingLine = line
        backlogLog.notice("\(line, privacy: .public)")
    }

    /// The most pages and encoded bytes a paged heads reply may span: the bound the client
    /// assembles to (`HydrangeaHeadsAssembly.maxPages` / `maxBytes`). Tests lower it.
    private var hydrangeaHeadsBound = (
        pages: HydrangeaHeadsAssembly.maxPages, bytes: HydrangeaHeadsAssembly.maxBytes)
    func setHydrangeaHeadsBound(pages: Int, bytes: Int) { hydrangeaHeadsBound = (pages, bytes) }

    /// Whether `pages` span more than `maxPages` pages or `maxBytes` encoded bytes, each page
    /// measured by the encoder of `wireDialect` exactly as the client measures what it receives.
    static func exceedsHydrangeaHeadsBound(
        _ pages: [HydrangeaHeadsReply], wireDialect: HydrangeaWireDialect,
        maxPages: Int, maxBytes: Int
    ) -> Bool {
        exceedsHydrangeaHeadsBound(
            pages, headSizes: [], wireDialect: wireDialect, maxPages: maxPages, maxBytes: maxBytes)
    }

    /// The same answer as above, with each page's size computed from the encoded sizes of its
    /// heads (`headSizes`, one per head of `pages` in order; nil where a head did not encode) and
    /// an encoding of the page with no heads, instead of encoding every page whole. A page is its
    /// fields around a definite-length array of heads, and an element's encoding does not depend
    /// on its neighbours, so `size(page) = size(page without heads) - header(0) + header(n) +
    /// sum of the heads` exactly (`pageSizeFromHeads`; a test compares it with a fresh encode).
    /// Without usable `headSizes` (empty, or not one per head) each page is encoded whole.
    static func exceedsHydrangeaHeadsBound(
        _ pages: [HydrangeaHeadsReply], headSizes: [Int?], wireDialect: HydrangeaWireDialect,
        maxPages: Int, maxBytes: Int, tally: EncodeTally? = nil
    ) -> Bool {
        guard pages.count <= maxPages else { return true }
        let encoder = CBOREncoder(wireDialect: wireDialect)
        let useSizes = headSizes.count == pages.reduce(0) { $0 + $1.heads.count }
            && !headSizes.isEmpty
        var total = 0
        var first = 0
        for page in pages {
            let size: Int?
            if useSizes {
                size = pageSizeFromHeads(
                    page, headSizes: headSizes[first..<(first + page.heads.count)],
                    wireDialect: wireDialect, tally: tally)
            } else {
                tally?.note()
                size = try? encoder.encode(page).count
            }
            first += page.heads.count
            total += size ?? maxBytes + 1
            if total > maxBytes { return true }
        }
        return false
    }

    /// What `CBOREncoder(wireDialect:).encode(page).count` gives, from the encoded sizes of
    /// `page`'s heads (nil entries: a head that did not encode) and one encoding of `page`
    /// without them; nil when the page does not encode. See `exceedsHydrangeaHeadsBound`.
    ///
    /// Assumption: a head encodes to the same bytes alone as inside a page. That holds except for
    /// the encoder's nesting limit (`CBORValue.maximumNestingDepth`): a head measured alone sits
    /// at depth 1 and inside a page at depth 3, so a head nested 62 or 63 levels deep would encode
    /// alone and make the whole page throw. Today's `HydrangeaHead` nests only a few levels, so
    /// this cannot happen; revisit if a head ever carries free-form nested data.
    static func pageSizeFromHeads(
        _ page: HydrangeaHeadsReply, headSizes: ArraySlice<Int?>,
        wireDialect: HydrangeaWireDialect, tally: EncodeTally? = nil
    ) -> Int? {
        guard headSizes.count == page.heads.count else { return nil }
        var heads = 0
        for size in headSizes {
            guard let size else { return nil }
            heads += size
        }
        let bare = HydrangeaHeadsReply(
            requestID: page.requestID, heads: [], appliedProjectPins: page.appliedProjectPins,
            pageIndex: page.pageIndex, pageCount: page.pageCount,
            unchangedProjects: page.unchangedProjects)
        tally?.note()
        guard let bareSize = try? CBOREncoder(wireDialect: wireDialect).encode(bare).count
        else { return nil }
        return bareSize - cborArrayHeaderBytes(count: 0)
            + cborArrayHeaderBytes(count: page.heads.count) + heads
    }

    /// Bytes of the head of a CBOR array of `count` items (RFC 8949 §3, the minimal form
    /// `CBORValue.serialized` writes).
    static func cborArrayHeaderBytes(count: Int) -> Int {
        switch count {
        case ..<24: 1
        case ..<0x100: 2
        case ..<0x1_0000: 3
        case ..<0x1_0000_0000: 5
        default: 9
        }
    }

    /// Counts the encoder calls a connection makes while building what it sends, so a test can
    /// hold a path to one encode per message. A reference type so the static page helpers can
    /// count into the connection's tally without touching actor state.
    final class EncodeTally {
        private(set) var calls = 0
        func note() { calls += 1 }
        func encode<T: Encodable>(
            _ value: T, wireDialect: HydrangeaWireDialect, options: CBOREncoder.Options
        ) throws -> Data {
            calls += 1
            return try CBOREncoder(wireDialect: wireDialect, options: options).encode(value)
        }
    }

    /// Every encode `sendChecked`, the connect-push sizing and the heads paging make. Read by tests.
    private let encodeTally = EncodeTally()
    var encodeCalls: Int { encodeTally.calls }

    /// How many times this connection logged a snapshot past the paging bound: at most once, so a
    /// peer that asks again on every reconnect does not repeat the line. Read by tests.
    private(set) var headsOverBoundLogCount = 0
    private(set) var lastHeadsOverBoundLine: String?

    private func noteHeadsOverBound(pageCount: Int) {
        guard headsOverBoundLogCount == 0 else { return }
        headsOverBoundLogCount = 1
        let line = "\(logPeer) heads snapshot spans \(pageCount) pages, past the paging bound "
            + "(\(hydrangeaHeadsBound.pages) pages, \(hydrangeaHeadsBound.bytes) bytes): refused "
            + "instead of streamed, the peer settles it as an unreachable holder"
        lastHeadsOverBoundLine = line
        backlogLog.notice("\(line, privacy: .public)")
    }

    private func refuseHydrangeaHeads(_ requestID: String) {
        send(.hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
            requestID: requestID, id: nil, reason: .internalError)))
    }

    /// `reply` cut into pages whose heads encode to at most `budget` bytes each (a single head
    /// over it gets a page of its own), in order, the applied pins riding the last page. One page
    /// is `[reply]` itself, unpaged and byte-identical to the reply an older host sends.
    static func hydrangeaHeadsPages(
        _ reply: HydrangeaHeadsReply, budget: Int, wireDialect: HydrangeaWireDialect
    ) -> [HydrangeaHeadsReply] {
        hydrangeaHeadsPages(
            reply, budget: budget, wireDialect: wireDialect, headSizes: nil, tally: nil)
    }

    /// `hydrangeaHeadsPages` given each head's encoded size already (`headSizes`, one per head of
    /// `reply`, nil where a head did not encode), so no head is encoded again. A `headSizes`
    /// that is not one per head is ignored and the heads are measured here.
    static func hydrangeaHeadsPages(
        _ reply: HydrangeaHeadsReply, budget: Int, wireDialect: HydrangeaWireDialect,
        headSizes: [Int?]?, tally: EncodeTally?
    ) -> [HydrangeaHeadsReply] {
        let encoder = CBOREncoder(wireDialect: wireDialect)
        let known = headSizes?.count == reply.heads.count ? headSizes : nil
        var pinBytes = 0
        for pin in reply.appliedProjectPins {
            tally?.note()
            pinBytes += (try? encoder.encode(pin).count) ?? budget
        }
        if !reply.unchangedProjects.isEmpty {
            tally?.note()
            pinBytes += (try? encoder.encode(reply.unchangedProjects).count) ?? budget
        }
        var groups: [[HydrangeaHead]] = []
        var current: [HydrangeaHead] = []
        var used = 0
        for (index, head) in reply.heads.enumerated() {
            let measured: Int?
            if let known {
                measured = known[index]
            } else {
                tally?.note()
                measured = try? encoder.encode(head).count
            }
            let size = measured ?? budget
            if !current.isEmpty, used + size > budget {
                groups.append(current)
                current = []
                used = 0
            }
            current.append(head)
            used += size
        }
        if !current.isEmpty, used + pinBytes > budget {
            groups.append(current)
            current = []
        }
        groups.append(current)
        guard groups.count > 1 else { return [reply] }
        return groups.enumerated().map { index, heads in
            HydrangeaHeadsReply(
                requestID: reply.requestID, heads: heads,
                appliedProjectPins: index == groups.count - 1 ? reply.appliedProjectPins : [],
                pageIndex: index, pageCount: groups.count,
                unchangedProjects: index == groups.count - 1 ? reply.unchangedProjects : [])
        }
    }

    /// `heads` (already projected and bounded for this client) less every project whose digest
    /// (`HydrangeaHeadsDigest.digest(of:)`) equals the one the client sent, and those projects,
    /// sorted. A project the client sent a digest for that has no heads here is not unchanged: it
    /// is absent from both, which the client reads as gone. Nil or empty `digests` (an older
    /// client, or one that holds nothing yet) leave `heads` whole.
    static func hydrangeaHeadsAfterDigests(
        _ heads: [HydrangeaHead], digests: [HydrangeaProjectHeadsDigest]?
    ) -> (heads: [HydrangeaHead], unchanged: [UUID]) {
        guard let digests, !digests.isEmpty else { return (heads, []) }
        let sent = Dictionary(digests.map { ($0.projectUUID, $0.digest) }) { first, _ in first }
        let held = HydrangeaHeadsDigest.digests(
            byProject: heads.filter { sent[$0.key.projectUUID] != nil })
        let unchanged = Set(held.compactMap { project, digest in
            sent[project] == digest ? project : nil
        })
        guard !unchanged.isEmpty else { return (heads, []) }
        return (
            heads.filter { !unchanged.contains($0.key.projectUUID) },
            unchanged.sorted { $0.uuidString < $1.uuidString })
    }

    /// Per-request shard-serve state for the §8.3 ack window: ids not yet sent + frames sent
    /// but not yet acked. The message loop is serial, so pumps and acks never interleave.
    private var hydrangeaShardQueues: [String: (projectUUID: UUID, pending: [String], unacked: Int)] = [:]

    /// Answer a `fetchHydrangeaManifests`: each id answers individually (data or notHeld), so a
    /// partial holder still serves what it has and the requester can fall through per id.
    /// Manifests are small and capped at 64/request — no window needed (unlike shards).
    private func serveHydrangeaManifestFetch(_ req: HydrangeaBlobsFetch) async {
        guard req.formatVersion <= HydrangeaFormat.version else {
            send(.hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                requestID: req.requestID, id: nil, reason: .unsupportedFormat)))
            return
        }
        for id in req.ids.prefix(HydrangeaBlobsFetch.maxManifestIDs) {
            if let blob = await bridge.hydrangeaManifestBlob(id: id, projectUUID: req.projectUUID) {
                send(.hydrangeaManifestData(HydrangeaBlobData(
                    requestID: req.requestID, projectUUID: req.projectUUID, id: id, blob: blob)))
            } else {
                send(.hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                    requestID: req.requestID, id: id, reason: .notHeld)))
            }
            await Task.yield()  // don't starve other connections on a long batch
        }
    }

    /// Answer a `fetchHydrangeaShards` under the ack window: enqueue, then pump. NOT the
    /// transcript fire-and-stream — shard frames are ~2 MiB each, so the server keeps at most
    /// `HydrangeaFormat.shardAckWindow` un-acked frames in flight (the transfer discipline).
    private func serveHydrangeaShardFetch(_ req: HydrangeaBlobsFetch) async {
        guard req.formatVersion <= HydrangeaFormat.version else {
            send(.hydrangeaShardUnavailable(HydrangeaBlobUnavailable(
                requestID: req.requestID, id: nil, reason: .unsupportedFormat)))
            return
        }
        hydrangeaShardQueues[req.requestID] = (
            req.projectUUID, Array(req.ids.prefix(HydrangeaBlobsFetch.maxShardIDs)), 0)
        await pumpHydrangeaShards(req.requestID)
    }

    private func pumpHydrangeaShards(_ requestID: String) async {
        guard var state = hydrangeaShardQueues[requestID] else { return }
        while state.unacked < HydrangeaFormat.shardAckWindow, !state.pending.isEmpty {
            let id = state.pending.removeFirst()
            if let blob = await bridge.hydrangeaShardBlob(id: id, projectUUID: state.projectUUID) {
                send(.hydrangeaShardData(HydrangeaBlobData(
                    requestID: requestID, projectUUID: state.projectUUID, id: id, blob: blob)))
                state.unacked += 1
            } else {
                // A miss is a tiny frame — answer it outside the window so a mostly-absent
                // batch settles fast.
                send(.hydrangeaShardUnavailable(HydrangeaBlobUnavailable(
                    requestID: requestID, id: id, reason: .notHeld)))
            }
            await Task.yield()
        }
        // Done only when nothing is pending AND everything sent was acked; otherwise park the
        // state for the next ack. (A requester that stops acking leaks only this small record,
        // reaped with the connection.)
        if state.pending.isEmpty && state.unacked == 0 {
            hydrangeaShardQueues[requestID] = nil
        } else {
            hydrangeaShardQueues[requestID] = state
        }
    }

    /// Answer a `fetchTranscript`: stream the requested events as ordered `transcriptChunk`
    /// batches, then a terminal `transcriptFetchComplete` (or `transcriptUnavailable` when we
    /// hold nothing / can't handle the format). `throughSeq` is the tip shipped — equal to the
    /// request's `afterSeq` when we're already current, so the requester learns there's no gap.
    ///
    /// Back-pressure (no ack window on this verb, unlike shards): batches stream inline while the
    /// link keeps up, exactly as before. The first batch back-pressure would hold moves the rest
    /// of the stream off the message loop (`deferTranscript`), where each batch waits for the
    /// backlog to drain, so pings, acks and `listSessions` are still answered meanwhile. Later
    /// fetches queue behind it, so fetches still finish in the order they arrived.
    private func serveTranscriptFetch(_ req: TranscriptFetch, waits: Bool = false) async {
        guard req.formatVersion <= TranscriptSyncFormat.version else {
            send(.transcriptUnavailable(TranscriptUnavailable(
                requestID: req.requestID, sessionID: req.sessionID, reason: .unsupportedFormat)))
            return
        }
        guard let served = await bridge.transcriptSource(req.sessionID, afterSeq: req.afterSeq)
        else {
            send(.transcriptUnavailable(TranscriptUnavailable(
                requestID: req.requestID, sessionID: req.sessionID, reason: .notHeld)))
            return
        }
        var stream = TranscriptStream(
            req: req, header: served.header, revertEpoch: served.revertEpoch,
            source: served.events)
        if !(await streamTranscript(&stream, waits: waits)) { deferTranscript(.stream(stream)) }
    }

    /// One transcript fetch being served: what it sends, and how far it has got. It holds the
    /// source's position, never the history: at most one decoded batch (`pending`) between sends.
    private struct TranscriptStream: Sendable {
        let req: TranscriptFetch
        let header: SessionHeader?
        let revertEpoch: UInt64?
        let source: any TranscriptEventSource
        var batchIndex = 0
        /// Read from `source` and not yet sent: the batch the gate held, or the part of one the
        /// frame cap halved that is still to go.
        var pending: [AgentEvent] = []
        var sourceExhausted = false
        /// The seq of the last event sent.
        var lastSentSeq: UInt64?
        /// Where the previous batch frame began in the connection's sequence of queued bytes
        /// (`framedBytesQueued`): the next batch waits until the transport has written up to
        /// there, i.e. until the batch before that frame is out. Nil before the first frame and
        /// after one that was not queued.
        var previousFrameStart: Int?
    }

    /// How often a deferred stream re-reads the backlog while its previous batch drains.
    private static let transcriptDrainPollInterval: Duration = .milliseconds(10)
    /// The longest a deferred stream waits for its own previous batch to be written, before it
    /// goes on under the bulk watermarks alone (`waitForOutboundCapacity`).
    static let transcriptDrainWaitCap: Duration = .seconds(5)
    private var transcriptDrainWait = ConnectionHandler.transcriptDrainWaitCap
    func setTranscriptDrainWaitCap(_ cap: Duration) { transcriptDrainWait = cap }

    /// Framed bytes (length prefix included, as the channel counts them) every send has handed
    /// the channel since the connection began. The transport writes in order, so
    /// `framedBytesWritten` is a position in that sequence: a stream reads its own frames'
    /// drain from it, whatever other sends queue behind them.
    private var framedBytesQueued = 0
    /// How much of `framedBytesQueued` the transport has written, nil when the channel cannot
    /// report its backlog.
    private var framedBytesWritten: Int? {
        connection.outboundBacklogBytes.map { framedBytesQueued - $0 }
    }
    /// Whether the transport has written everything queued before `position`: true with no
    /// position (the stream's last frame was not queued) or a channel that cannot say.
    private func framedBytesDrained(through position: Int?) -> Bool {
        guard let position, let written = framedBytesWritten else { return true }
        return written >= position
    }

    private enum DeferredTranscript: Sendable {
        case request(TranscriptFetch)
        case stream(TranscriptStream)
    }

    /// Transcript fetches back-pressure moved off the message loop, oldest first, and the task
    /// serving them (nil when none is deferred).
    private var deferredTranscripts: [DeferredTranscript] = []
    private var transcriptFetchTask: Task<Void, Never>?

    private func deferTranscript(_ item: DeferredTranscript) {
        guard !closed else { return }
        deferredTranscripts.append(item)
        guard transcriptFetchTask == nil else { return }
        transcriptFetchTask = Task { [weak self] in await self?.serveDeferredTranscripts() }
    }

    private func serveDeferredTranscripts() async {
        while !closed, !Task.isCancelled, !deferredTranscripts.isEmpty {
            switch deferredTranscripts.removeFirst() {
            case .request(let req):
                await serveTranscriptFetch(req, waits: true)
            case .stream(var stream):
                _ = await streamTranscript(&stream, waits: true)
            }
        }
        transcriptFetchTask = nil
    }

    /// Sends `stream`'s remaining batches, then its terminal `transcriptFetchComplete`. With
    /// `waits`, each batch first waits out back-pressure; without, it stops at the first batch
    /// back-pressure would hold and returns false, `stream` positioned at that batch. Returns
    /// true once the stream is done, or the connection closed under it.
    ///
    /// Batches come from the stream's source one at a time (decoded on demand, never the whole
    /// history), and at most two encoded batches are in flight: batch n+1 is read and decoded
    /// while batch n drains, and is sealed only once the transport has written everything queued
    /// before batch n, i.e. batch n-1 is out (read from this stream's own position in the queue,
    /// so lane traffic or another stream behind it never holds it; the wait is capped at
    /// `transcriptDrainWaitCap`). The bulk capacity wait alone does not
    /// give that bound: it engages above `bulkHighWater` (8 MiB) and frees at half that, so ~0.5
    /// MiB batches could stack sixteen deep before it held anything, and the per-batch
    /// reservation (a 16 MiB estimate against a 252 MiB peer allowance) does not count batches
    /// either. Both still apply on top. A channel that cannot report its backlog gets neither
    /// bound, as before. Deferred, the drain is polled every `transcriptDrainPollInterval`,
    /// ending when the connection closes or is shed.
    private func streamTranscript(_ stream: inout TranscriptStream, waits: Bool) async -> Bool {
        let req = stream.req
        let activeTask = HydrangeaActiveTasks.shared.begin("transcript-fetch session=\(req.sessionID.rawValue.prefix(8))")
        defer { HydrangeaActiveTasks.shared.end(activeTask) }
        while true {
            if stream.pending.isEmpty, !stream.sourceExhausted {
                do {
                    stream.pending = try await stream.source.nextBatch(
                        maxEvents: TranscriptChunk.maxEventsPerBatch)
                } catch {
                    // The source could not read on (or its transcript was reverted under it): end
                    // unavailable, never complete, so the requester keeps its mirror where it was.
                    send(.transcriptUnavailable(TranscriptUnavailable(
                        requestID: req.requestID, sessionID: req.sessionID, reason: .internalError)))
                    return true
                }
                if stream.pending.isEmpty { stream.sourceExhausted = true }
                guard !closed, !shedForBacklog else { return true }
            }
            if stream.pending.isEmpty { break }
            if waits {
                guard await waitForOutboundCapacity() else { return true }
                // Only this stream's own frames are waited for: other traffic queued behind them
                // does not hold it, and a link that stops draining them is the bulk gate's and the
                // shed rule's to end. Past the cap the stream goes on under the bulk watermarks.
                let waitStarted = backpressureNow()
                while !framedBytesDrained(through: stream.previousFrameStart),
                      waitStarted.duration(to: backpressureNow()) < transcriptDrainWait
                {
                    try? await Task.sleep(for: Self.transcriptDrainPollInterval)
                    guard !Task.isCancelled, await waitForOutboundCapacity() else { return true }
                }
            } else if outboundBulkIsPaused() {
                return false
            } else if !framedBytesDrained(through: stream.previousFrameStart) {
                return false
            }
            // Reserve the batch's bytes before it is encoded: inline, a full allowance defers the
            // rest of the stream exactly as back-pressure does; deferred, the stream waits its
            // turn (FIFO) for the peer and process allowances to drain.
            let reservation: ByteReservation
            if waits {
                guard let granted = await account.reserve(transcriptBatchEstimate) else {
                    if !closed, !shedForBacklog {
                        shed(
                            backlog: connection.outboundBacklogBytes ?? 0,
                            reason: "outbound budget closed")
                    }
                    return true
                }
                guard !closed, !shedForBacklog else { return true }
                reservation = granted
            } else {
                guard let granted = account.tryReserve(transcriptBatchEstimate) else { return false }
                reservation = granted
            }
            // A batch over the frame cap is halved until it fits; the requester applies batches
            // in arrival order and ignores `batchIndex`, so a skipped batch would commit a gap.
            var count = stream.pending.count
            var sentCount: Int
            var outcome: SendOutcome
            let queuedBefore = framedBytesQueued
            repeat {
                sentCount = count
                outcome = sendChecked(.transcriptChunk(TranscriptChunk(
                    requestID: req.requestID, sessionID: req.sessionID,
                    batchIndex: stream.batchIndex, events: Array(stream.pending.prefix(count)))))
                count /= 2
            } while outcome == .refusedOverCap && count > 0
            // `send` has handed the sealed frame to the channel, which charged its exact bytes.
            reservation.release()
            // Where this frame began in the queue: the next batch waits until the transport has
            // written up to there. Set whenever the send succeeded, however the backlog moved
            // during the encode: a link that drained more than the frame's size meanwhile leaves
            // `after <= before`, but the position is still valid and already written
            // (`framedBytesDrained` is true then), so the gate stays armed for the batch after.
            // A frame that was not sent was never queued and leaves nothing to wait for.
            stream.previousFrameStart = outcome == .sent ? queuedBefore : nil
            guard outcome == .sent else {
                // One event over the cap, or a batch that could not be encoded: the stream ends
                // unavailable, never complete, so the requester keeps its mirror where it was.
                send(.transcriptUnavailable(TranscriptUnavailable(
                    requestID: req.requestID, sessionID: req.sessionID, reason: .internalError)))
                return true
            }
            stream.batchIndex += 1
            stream.lastSentSeq = stream.pending[sentCount - 1].seq
            // The sent batch is dropped whole (not kept as an emptied array with its capacity)
            // before the stream parks: a deferred stream holds this struct between batches.
            if sentCount == stream.pending.count {
                stream.pending = []
            } else {
                stream.pending.removeFirst(sentCount)
            }
            await Task.yield()  // don't starve other connections on a long transcript
        }
        var headerJSON: Data?
        if req.afterSeq == 0, let header = stream.header {
            headerJSON = try? header.encodedForWire()
        }
        send(.transcriptFetchComplete(TranscriptFetchComplete(
            requestID: req.requestID, sessionID: req.sessionID,
            throughSeq: stream.lastSentSeq ?? req.afterSeq, headerJSON: headerJSON,
            revertEpoch: stream.revertEpoch)))
        return true
    }

    /// Answer a `castSubscribe` (mesh casting): record the subscription (live casts flow from
    /// `deliver` after this), then serve one catch-up pass per (origin, channel) held — at the
    /// peer's scope, honoring its channel filter and cursors. Batches interleave with live
    /// `casts`; the client's identity-key dedup makes the overlap harmless (at-least-once
    /// delivery, exactly-once apply).
    private func serveCastSubscribe(_ sub: CastSubscribe) async {
        guard sub.formatVersion <= CastFormat.version else { return }  // future format: inert
        castSubscribed = true
        castChannels = sub.channels.map(Set.init)
        var cursors: [String: UInt64] = [:]
        for cursor in sub.cursors {
            cursors["\(cursor.originHostID)\u{1}\(cursor.channel)"] = cursor.afterSeq
        }
        for tip in await bridge.castTips() {
            if let castChannels, !castChannels.contains(tip.channel) { continue }
            guard grantedScope >= CastChannelRegistry.minimumScope(for: tip.channel) else { continue }
            // Table E: a guest is served only the channels its grant admits by name.
            guard mayReceiveCast(channel: tip.channel) else { continue }
            // Vault plan §6.1: `vault.audit` only to a member that advertised `canHoldVaultEntries`; skipped whole.
            guard CastChannelRegistry.vaultAdmits(
                channel: tip.channel, isGuest: peerIsGuest, holdsVaultEntries: clientHoldsVaultEntries)
            else { continue }
            // Never serve a peer its own casts back — it is the authority for them.
            guard tip.originHostID != deviceID else { continue }
            let after = cursors["\(tip.originHostID)\u{1}\(tip.channel)"] ?? 0
            // Pieces a bisected batch added, so later batches keep counting up after them.
            var extraBatches = 0
            catchUp: for batch in await bridge.castCatchUp(
                origin: tip.originHostID, channel: tip.channel, afterSeq: after
            ) {
                var pending = [batch]
                while !pending.isEmpty {
                    let piece = pending.removeFirst()
                    let numbered = CastCatchUp(
                        originHostID: piece.originHostID, channel: piece.channel,
                        mode: piece.mode, batchIndex: batch.batchIndex + extraBatches,
                        casts: piece.casts, complete: piece.complete, tipSeq: piece.tipSeq,
                        reset: piece.reset)
                    switch sendChecked(.castCatchUp(numbered)) {
                    case .sent:
                        if !pending.isEmpty { extraBatches += 1 }
                    case .refusedOverCap where piece.casts.count > 1:
                        // Halve it: `reset` stays on the first half (it must precede every row
                        // it clears) and `complete` on the second.
                        pending.insert(contentsOf: Self.castCatchUpHalves(piece), at: 0)
                    case .refusedOverCap, .notSent:
                        // One cast over the cap: stop this (origin, channel) here rather than
                        // skip it. Later casts would move the subscriber's cursor past it, a gap;
                        // stopping leaves the cursor before it, so the next subscribe asks again.
                        break catchUp
                    }
                }
                await Task.yield()  // don't starve other connections on a large backlog
            }
        }
    }

    /// `batch` cut in two at its middle cast, both halves keeping its `batchIndex` (the caller
    /// renumbers), the first carrying its `reset`, the second its `complete`.
    static func castCatchUpHalves(_ batch: CastCatchUp) -> [CastCatchUp] {
        let middle = batch.casts.count / 2
        return [
            CastCatchUp(
                originHostID: batch.originHostID, channel: batch.channel, mode: batch.mode,
                batchIndex: batch.batchIndex, casts: Array(batch.casts[..<middle]),
                complete: false, tipSeq: batch.tipSeq, reset: batch.reset),
            CastCatchUp(
                originHostID: batch.originHostID, channel: batch.channel, mode: batch.mode,
                batchIndex: batch.batchIndex, casts: Array(batch.casts[middle...]),
                complete: batch.complete, tipSeq: batch.tipSeq, reset: false),
        ]
    }

    // MARK: - Broadcast fan-out (per-subscription + verbosity filtering, SYNC §5.5)

    func deliver(_ broadcast: HostBroadcast) async {
        guard session != nil else { return }
        // Tenancy plan §7.1, table B: a guest receives a broadcast only as its guest verdict
        // projects it (nil: never). The arms below then apply their own gates as for a member.
        var broadcast = broadcast
        if peerIsGuest {
            guard let projected = await guestBroadcast(broadcast) else { return }
            guard session != nil, !closed else { return }
            broadcast = projected
        }
        switch broadcast {
        case .events(let sid, let events):
            guard let verbosity = subscriptions[sid], verbosity != .statusOnly else {
                // statusOnly clients still want terminal runFinished for the session.
                if subscriptions[sid] == .statusOnly {
                    let terminal = events.filter { if case .runFinished = $0.kind { return true } else { return false } }
                    if !terminal.isEmpty { send(.events(EventBatch(sessionID: sid, events: terminal))) }
                }
                return
            }
            let filtered = verbosity == .full ? events : events.filter { !isPartialDelta($0) }
            if !filtered.isEmpty { send(.events(EventBatch(sessionID: sid, events: filtered))) }
        case .approvalRequested(let req):
            if subscriptions[req.sessionID] != nil {
                send(.approvalRequested(req))
            } else if clientServesTreeApprovals, !subscriptions.isEmpty {
                // One tree per broadcast, not one per subscription: asking the bridge for each
                // subscribed ancestor's descendants rebuilt the whole tree from the session list
                // every time, so a viewer with N open sessions paid N list walks per approval.
                let tree = WorkerSessionTree(await bridge.sessionSummaries())
                let inSubtree = subscriptions.keys.contains {
                    $0 != req.sessionID && tree.contains(req.sessionID, inSubtreeOf: $0)
                }
                if inSubtree { send(.approvalRequested(req)) }
            }
        case .approvalResolved(let resolved):
            send(.approvalResolved(resolved))  // harmless to all; clients dismiss by id
        case .sessionUpdated(let summary):
            send(.sessionUpdated(summary))
        case .sessionList(let list):
            sendSnapshot(.sessionList, .sessionList(list))  // a deletion: clients replace their mirrored list
        case .dashboard(let snapshot):
            sendSnapshot(.dashboard, .dashboard(snapshot))  // Home/Projects/To-Dos refresh
        case .toolSummaries(let sid, let summaries):
            // Only viewers actually subscribed to this session care (mesh session sync); scope it
            // like `.events`. Verbosity is irrelevant — a summary line is a tiny status detail, so
            // even a statusOnly subscriber gets it. An empty set carries nothing, so skip it.
            if subscriptions[sid] != nil, !summaries.isEmpty {
                send(.toolSummaries(ToolSummaryBatch(sessionID: sid, summaries: summaries)))
            }
        case .transcriptReverted(let sid, let throughSeq, let revertEpoch):
            // A revert/undo truncated the transcript. Send it to EVERY device, not just this
            // session's live subscribers — unlike `.events` (a firehose only a viewer wants), a
            // revert is a tiny structural fact any device holding a *copy* must apply. Peer Macs
            // proactively mirror sessions they aren't viewing (via `fetchTranscript`, which never
            // registers a subscription), and phones keep an offline `SessionCache`; both truncate
            // that stored copy on receipt (`applyPeerRevert`/`SessionCache.truncateEvents`) whether
            // or not the session is on screen. Scoping to subscribers left those background copies
            // holding the reverted tail — a later open re-seeded it through the grow-only merge, and
            // the mirror coordinator only ever *grows* a mirror, so nothing healed it. Broadcasting
            // unconditionally (like `.sessionUpdated`/`.sessionList`) is what makes undo converge
            // across the mesh; the message is a `(sessionID, throughSeq)` pair, so the fan-out is
            // cheap and a no-op on any device that holds nothing for `sid`.
            send(.transcriptReverted(TranscriptReverted(
                sessionID: sid, throughSeq: throughSeq, revertEpoch: revertEpoch)))
        case .macPairRequested(let req):
            // Forward a Mac-pair confirm to control-scope clients so the phone that shared the join
            // code can approve it. Old clients ignore the unknown tag; a view/approve-scope client
            // isn't trusted to grant another Mac control, so it never sees the prompt.
            if grantedScope >= .control { send(.macPairRequested(req)) }
        case .macPairResolved(let deviceID, let approved):
            if grantedScope >= .control { send(.macPairResolved(deviceID, approved)) }
        case .casts(let casts):
            // Mesh casting: only subscribed, cast-capable clients; honor the channel filter +
            // per-channel scope; and echo suppression — never send a peer casts it originated
            // (it's the authority for them; the bounce would be pure waste).
            guard clientCasts, castSubscribed else { return }
            let filtered = casts.filter { cast in
                cast.originHostID != deviceID
                    && (castChannels?.contains(cast.channel) ?? true)
                    && grantedScope >= CastChannelRegistry.minimumScope(for: cast.channel)
                    && mayReceiveCast(channel: cast.channel)  // table E
                    && CastChannelRegistry.vaultAdmits(  // vault plan §6.1
                        channel: cast.channel, isGuest: peerIsGuest,
                        holdsVaultEntries: clientHoldsVaultEntries)
            }
            if !filtered.isEmpty { send(.casts(CastBatch(casts: filtered))) }
        case .settings(let settings):
            // Account-level; every device converges on the host's truth regardless of scope or
            // subscriptions. An older client ignores the unknown `settings` tag.
            send(.settings(settings))
        case .intelligenceCatalog(let catalog):
            // Only where we advertised routing — a client that never got a ladder in its welcome
            // has no rail to refresh, and the frame would be metered relay bytes for nothing.
            guard clientRoutesIntelligence else { return }
            send(.intelligenceCatalog(catalog))
        case .hydrangeaHeadAdvanced(let head):
            // Hydrangea replication push (HYDRANGEA_SHARDING §8.2 step 1): only mirror-capable
            // clients (Macs/runners that advertised `canMirrorHydrangea`) — a phone holds no
            // store and would drop it anyway; skipping saves the metered relay bytes.
            guard clientMirrorsHydrangea else { return }
            guard HydrangeaTraceHeads.mayPush(head, peerServesTrace: clientServesHydrangeaTrace)
            else { return }
            if clientReadsHydrangeaWriterHeads {
                pushHydrangeaHeadAdvanced(head)
            } else if isWriterDiscriminated(head.key) {
                let current = hydrangeaHeadsForClient(
                    await bridge.hydrangeaHeads(projectUUID: head.key.projectUUID))
                guard let projected = current.first(where: {
                    $0.key == head.key && $0.manifestID == head.manifestID
                        && $0.ownerGeneration == head.ownerGeneration
                        && $0.snapshotSeq == head.snapshotSeq
                }) else { return }
                pushHydrangeaHeadAdvanced(projected)
            } else {
                guard let projected = hydrangeaHeadsForClient([head]).first else { return }
                pushHydrangeaHeadAdvanced(projected)
            }
        case .hydrangeaStorageChanged(let presence):
            guard clientMirrorsHydrangea else { return }
            send(.hydrangeaStorageChanged(presence))
        case .hydrangeaLockLedgerAdvanced(let head):
            // Lock-ledger push (HYDRANGEA_SHARDING §17.5): same mirror gate — members chain-sync
            // the `lock` stream and re-fold; phones hold no store (inert, D13).
            guard clientMirrorsHydrangea else { return }
            send(.hydrangeaLockLedgerAdvanced(head))
        }
    }

    // MARK: - Head-advance fan-out coalescing

    /// Head advances held while the link is behind, newest per writer-discriminated stream key,
    /// in first-held order. Heads are state, not events (§8.2): only the newest per key matters
    /// to the client, so a slow reader gets one frame per key once it catches up instead of every
    /// advance in between (build 1025: 14.96 MB of `hydrangeaHeadAdvanced` queued on one link,
    /// trace heads moving once a second per session).
    ///
    /// The exception is equivocation: two heads at one position with different manifests are
    /// both held and sent, in order, because the client marks the key conflicted only when it
    /// sees both (`recordPeerHead`); collapsing them would hand it one as if it were clean.
    private var heldHeadAdvances: [HydrangeaStoredHeadKey: [HydrangeaHead]] = [:]
    private var heldHeadAdvanceOrder: [HydrangeaStoredHeadKey] = []
    private var headAdvanceFlushTask: Task<Void, Never>?

    /// The held advances' manifest ids in the order a flush sends them. Read by tests.
    var heldHeadAdvanceManifestIDs: [String] {
        heldHeadAdvanceOrder.flatMap { heldHeadAdvances[$0] ?? [] }.map(\.manifestID)
    }

    /// Whether a flush loop is waiting for the link to catch up. Read by tests.
    var headAdvanceFlushPending: Bool { headAdvanceFlushTask != nil }

    /// The most encoded head-advance bytes one flush tick (`snapshotFlushInterval`) sends. Build
    /// 1026 flushed every held key in one loop the moment the backlog dipped under 2 MiB, which
    /// queued 9.5 to 11.7 MB at a time; a tick now stops at this budget, cut between heads (one
    /// head is never split: a head over the budget goes alone in its own tick).
    static let headAdvanceFlushBudgetBytes = 1024 * 1024
    private var headAdvanceFlushBudget = ConnectionHandler.headAdvanceFlushBudgetBytes
    func setHeadAdvanceFlushBudget(_ bytes: Int) { headAdvanceFlushBudget = bytes }
    /// The current tick's start and the head-advance bytes sent in it.
    private var headAdvanceTick: (start: ContinuousClock.Instant, bytes: Int)?
    /// Head-advance bytes sent per tick, oldest first, the current tick last (the newest 64).
    /// Read by tests.
    private var closedHeadAdvanceTicks: [Int] = []
    var headAdvanceTickBytes: [Int] { closedHeadAdvanceTicks + [headAdvanceTick?.bytes ?? 0] }

    /// Every advance goes through the hold, in place of any older held head for its key, so a
    /// burst shares one per-tick budget whatever the backlog. While no flush is waiting, this
    /// tick's share of the budget goes out at once; the rest waits for later ticks, and for the
    /// link to be back under the snapshot rule's 2 MiB mark.
    private func pushHydrangeaHeadAdvanced(_ head: HydrangeaHead) {
        guard !closed else { return }
        let head = boundedRetention(head)
        let key = HydrangeaStoredHeadKey(head: head)
        if let held = heldHeadAdvances[key] {
            heldHeadAdvances[key] = Self.coalescedHeadAdvances(held, adding: head)
        } else {
            heldHeadAdvanceOrder.append(key)
            heldHeadAdvances[key] = [head]
        }
        guard headAdvanceFlushTask == nil, sendHeldHeadAdvancesWithinBudget() else { return }
        headAdvanceFlushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.snapshotFlushInterval)
                guard let self, await self.flushHeldHeadAdvances() else { return }
            }
        }
    }

    /// Returns whether the flush loop should keep waiting.
    private func flushHeldHeadAdvances() -> Bool {
        guard !closed else {
            heldHeadAdvances.removeAll()
            heldHeadAdvanceOrder.removeAll()
            headAdvanceFlushTask = nil
            return false
        }
        guard !sendHeldHeadAdvancesWithinBudget() else { return true }
        headAdvanceFlushTask = nil
        return false
    }

    /// Sends held advances in held order until the tick's budget, the backlog or the connect cap
    /// stops it. Returns whether anything is still held.
    private func sendHeldHeadAdvancesWithinBudget() -> Bool {
        guard !heldHeadAdvanceOrder.isEmpty else { return false }
        guard !outboundIsBehind, !connectCapHolding else { return true }
        let now = backpressureNow()
        if let tick = headAdvanceTick, tick.start.duration(to: now) < Self.snapshotFlushInterval {
            // Still inside the current tick.
        } else {
            if let tick = headAdvanceTick {
                closedHeadAdvanceTicks = Array((closedHeadAdvanceTicks + [tick.bytes]).suffix(63))
            }
            headAdvanceTick = (now, 0)
        }
        let encoder = CBOREncoder(wireDialect: wireDialect)
        while let key = heldHeadAdvanceOrder.first {
            var heads = heldHeadAdvances[key] ?? []
            while let head = heads.first {
                let message = HostMsg.hydrangeaHeadAdvanced(head)
                let size = (try? encoder.encode(message).count) ?? 0
                let used = headAdvanceTick?.bytes ?? 0
                guard used == 0 || used + size <= headAdvanceFlushBudget,
                    connectCapAdmits(message, bytes: size)
                else {
                    heldHeadAdvances[key] = heads
                    return true
                }
                send(message)
                headAdvanceTick?.bytes = used + size
                heads.removeFirst()
            }
            heldHeadAdvances[key] = nil
            heldHeadAdvanceOrder.removeFirst()
        }
        return false
    }

    /// One key's held advances (oldest first) after `head` arrives. An older position never
    /// replaces a newer one, and a repeat of a held head is dropped. A same-position head with
    /// another manifest is kept beside it (a conflict the client must see). A newer position
    /// replaces everything held except heads in such a conflict, which still go out first.
    static func coalescedHeadAdvances(
        _ held: [HydrangeaHead], adding head: HydrangeaHead
    ) -> [HydrangeaHead] {
        func position(_ head: HydrangeaHead) -> (UInt64, UInt64) {
            (head.ownerGeneration, head.snapshotSeq)
        }
        guard let newest = held.last else { return [head] }
        if position(head) < position(newest) { return held }
        if position(head) == position(newest) {
            guard !held.contains(where: {
                position($0) == position(head) && $0.manifestID == head.manifestID
            }) else { return held }
            return held + [head]
        }
        let conflicted = held.filter { candidate in
            held.contains {
                position($0) == position(candidate) && $0.manifestID != candidate.manifestID
            }
        }
        return conflicted + [head]
    }

    // MARK: - Connect push cap

    // What a connection sends unsolicited in its first `connectPushWindow` is capped at
    // `connectPushBudgetBytes` (build 1026: about 40 MB queued in the first 40 s of one
    // connection). The capped sends are the wholesale snapshot fan-outs (`sessionList`,
    // `dashboard`), head advances, and the pushes `SyncHost.register` makes. Past the budget
    // they wait: a snapshot is owed (one current copy, as under backlog), head advances stay held
    // in the coalescer, and register pushes are kept in order. All of it goes once
    // the window has closed and the link is under the snapshot mark, or sooner for what the
    // client asks for (an explicit `listSessions` is answered at once and settles the owed list).
    // Credential revocations and register pushes under `connectSmallPushBytes` are not held (a
    // push still queues behind an earlier deferred one of its kind, so the older copy never
    // overwrites it).
    // Solicited replies (`listSessions`, heads) are never capped and are not counted.
    static let connectPushBudgetBytes = 4 * 1024 * 1024
    static let connectPushWindow: Duration = .seconds(30)
    private var connectPushCap = (
        bytes: ConnectionHandler.connectPushBudgetBytes, window: ConnectionHandler.connectPushWindow)
    func setConnectPushCap(bytes: Int, window: Duration) { connectPushCap = (bytes, window) }
    /// When the welcome went out; nil before it.
    private var connectedAt: ContinuousClock.Instant?
    private var connectPushBytes = 0
    /// What the cap deferred, by message kind (counts), for the one log line.
    private var connectDeferredCounts: [String: Int] = [:]
    /// The deferred register pushes, in order.
    private var connectDeferredPushes: [HostMsg] = []
    private var connectDeferralTask: Task<Void, Never>?
    /// The line this connection logged about what the cap deferred (at most one). Read by tests.
    private(set) var lastConnectDeferralLine: String?
    private(set) var connectDeferralLogCount = 0

    private var connectWindowOpen: Bool {
        guard let connectedAt else { return false }
        return connectedAt.duration(to: backpressureNow()) < connectPushCap.window
    }

    /// Whether unsolicited sends are being held for the cap: once one was deferred, everything
    /// after it in the window waits too, so nothing small slips past a deferred snapshot.
    private var connectCapHolding: Bool { connectWindowOpen && !connectDeferredCounts.isEmpty }

    /// Charges `message` (`bytes` when the caller measured it) to the cap and answers whether it
    /// may go now; outside the window always. A refusal is counted for the log and starts the
    /// release loop.
    private func connectCapAdmits(_ message: HostMsg, bytes: Int? = nil) -> Bool {
        guard connectWindowOpen else { return true }
        if !connectCapHolding {
            let size = bytes ?? connectPushSize(message)
            if connectPushBytes + size <= connectPushCap.bytes {
                connectPushBytes += size
                return true
            }
        }
        connectDeferredCounts[Self.kindName(message), default: 0] += 1
        startConnectDeferralRelease()
        return false
    }

    /// The size `message` is charged to the cap at: its encoded length.
    private func connectPushSize(_ message: HostMsg) -> Int {
        measureConnectPush(message).size
    }

    /// `connectPushSize`, and, when the frame `sendChecked` will seal for `message` has exactly
    /// the bytes just measured, those bytes (`encoded`) so it is not encoded a second time. The
    /// cap is charged at the size of the encoding with no options; a client that negotiated byte
    /// strings gets a different encoding sealed (`encoderOptions` in `sendChecked`), which is
    /// not reusable, so for it `encoded` is nil and the charge stays what it always was.
    func measureConnectPush(_ message: HostMsg) -> (size: Int, encoded: Data?) {
        guard let outbound = try? outboundMessage(message),
            let plaintext = try? encodeTally.encode(
                outbound, wireDialect: wireDialect, options: [])
        else { return (0, nil) }
        return (plaintext.count, clientReceivesByteStrings ? nil : plaintext)
    }

    /// A push this small is control traffic, not a flood: it goes out while the cap is holding
    /// (charged, never refused), so an auth status or a head's credential is not held for the
    /// window behind two session lists.
    static let connectSmallPushBytes = 16 * 1024

    /// `send` for a push the client did not ask for, through the connect cap.
    ///  - A revocation is never held (the receiver must stop using a deleted credential at
    ///    once) and is not charged, so none is ever queued behind the cap.
    ///  - A message whose kind is still deferred queues behind it, whatever the window or the
    ///    cap say: a newer push admitted past an older deferred copy would be overwritten by it
    ///    when it was released (`agentAuthStatus`, `relayMembership`, `runnerPoolCredential`
    ///    each replace the receiver's copy).
    ///  - Small pushes go out through the hold.
    func sendUnsolicited(_ message: HostMsg) {
        let kind = Self.kindName(message)
        if case .credentialRevoked = message {
            send(message)
            return
        }
        if connectDeferredPushes.contains(where: { Self.kindName($0) == kind }) {
            connectDeferredPushes.append(message)
            return
        }
        // Measured once while the window is open: the same size charges the cap below and, for a
        // client that takes the same encoding, the same bytes are sealed.
        var measured: (size: Int, encoded: Data?)?
        if connectWindowOpen {
            let now = measureConnectPush(message)
            measured = now
            if now.size <= Self.connectSmallPushBytes {
                connectPushBytes += now.size
                _ = sendChecked(message, encoded: now.encoded)
                return
            }
        }
        guard !connectCapAdmits(message, bytes: measured?.size) else {
            _ = sendChecked(message, encoded: measured?.encoded)
            return
        }
        // Every one is kept, in order.
        connectDeferredPushes.append(message)
    }

    private func startConnectDeferralRelease() {
        guard connectDeferralTask == nil else { return }
        connectDeferralTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.snapshotFlushInterval)
                guard let self, await self.releaseConnectDeferrals() else { return }
            }
        }
    }

    /// Sends the deferred register pushes once the window has closed and the link keeps up (owed
    /// snapshots and held heads go through their own loops on the same condition). Returns
    /// whether the release loop should keep waiting.
    private func releaseConnectDeferrals() -> Bool {
        guard !closed else {
            noteConnectDeferrals()
            connectDeferredPushes.removeAll()
            connectDeferralTask = nil
            return false
        }
        guard !connectWindowOpen, !outboundIsBehind else { return true }
        noteConnectDeferrals()
        connectDeferralTask = nil
        let pushes = connectDeferredPushes
        connectDeferredPushes.removeAll()
        for push in pushes { send(push) }
        return false
    }

    private func noteConnectDeferrals() {
        guard connectDeferralLogCount == 0, !connectDeferredCounts.isEmpty else { return }
        connectDeferralLogCount = 1
        let line = "connect push cap for \(logPeer): \(connectPushBytes) of "
            + "\(connectPushCap.bytes) unsolicited bytes in the first \(connectPushCap.window) "
            + "went out; deferred to the end of it: \(Self.tally(connectDeferredCounts)), "
            + "\(heldHeadAdvanceOrder.count) head key(s) held"
        lastConnectDeferralLine = line
        backlogLog.notice("\(line, privacy: .public)")
    }

    /// Push this device's relay credential (mesh P2). Called by `SyncHost` after
    /// registration, off the hello path — minting is a network round-trip that must not
    /// stall the welcome.
    func deliverRelayMembership(_ membership: WireRelayMembership) {
        sendUnsolicited(.relayMembership(membership))
    }

    /// Share the owner's runner-pool credential (HYDRANGEA_RUNNER item 4). Control scope
    /// only — the credential grants pool management (provision/stop/cap), the same trust tier
    /// as the other control verbs. Called by `SyncHost` after registration.
    func deliverRunnerPoolCredential(_ credential: WireRunnerPoolCredential) {
        // Never to a guest (tenancy plan §7.1, N1), whatever scope its grant implies.
        guard !peerIsGuest, grantedScope >= .control, session != nil else { return }
        sendUnsolicited(.runnerPoolCredential(credential))
    }

    /// Ask this device for the credentials the runner lacks (HYDRANGEA_RUNNER §6). Approve
    /// scope — the same trust that lets a device answer approvals lets it be asked for (and
    /// volunteer) credentials; the reply only ever carries boxes sealed to the runner's key.
    /// Called by `SyncHost` after registration.
    func deliverCredentialNeed(_ need: WireCredentialNeed) {
        guard !peerIsGuest, grantedScope >= .approve, session != nil else { return }  // N1
        // Vault plan §6.1: no vault kind is asked of a client that did not advertise `canHoldVaultEntries`.
        var need = need
        if !clientHoldsVaultEntries, need.kinds.contains(where: \.isVaultEntry) {
            let kinds = need.kinds.filter { !$0.isVaultEntry }
            guard !kinds.isEmpty else { return }
            need = WireCredentialNeed(kinds: kinds, sealingPublicKey: need.sealingPublicKey)
        }
        sendUnsolicited(.credentialNeeded(need))
    }

    /// Enroll this connection in the host's mesh AFM queue (HYDRANGEA_RUNNER §5) when the
    /// peer offered execution at hello. Approve scope — the same trust bar as the other runner
    /// verbs, and a request's inputs are digests of the user's own sessions. Runs between the
    /// hello and the message loop; `withdrawIntelligenceWorker` (from `close()`) awaits the
    /// enrollment before withdrawing, so the pair is ordered even against an immediate drop.
    private func registerIntelligenceWorkerIfOffered() {
        // A guest is never enrolled (tenancy plan §7.1, N1): a request's inputs are digests of
        // the user's sessions.
        guard !closed, !peerIsGuest, intelligenceWorkerRegistration == nil,
              grantedScope >= .approve,
              let profile = clientIntelligenceProfile, !deviceID.isEmpty
        else { return }
        let deviceID = self.deviceID
        let connectionID = id.uuidString
        intelligenceWorkerRegistration = Task { [weak self, bridge] in
            await bridge.intelligenceWorkerConnected(
                deviceID: deviceID, connectionID: connectionID, profile: profile,
                send: { [weak self] request in
                    await self?.deliverIntelligenceRequest(request)
                })
        }
    }

    /// Withdraw this connection's worker enrollment on teardown. Keyed by the handler id, so a
    /// superseded (deduped) connection's close can't unregister its live replacement; ordered
    /// behind the enrollment task so the withdraw can never land first and leave a ghost.
    private func withdrawIntelligenceWorker() {
        guard let registration = intelligenceWorkerRegistration else { return }
        intelligenceWorkerRegistration = nil
        let deviceID = self.deviceID
        let connectionID = id.uuidString
        Task { [bridge] in
            await registration.value
            await bridge.intelligenceWorkerDisconnected(
                deviceID: deviceID, connectionID: connectionID)
        }
    }

    /// Push one delegated intelligence job at this device (HYDRANGEA_RUNNER §5) — the mesh
    /// AFM queue's send leg. The device answers `ClientMsg.intelligenceResult` with the same id.
    func deliverIntelligenceRequest(_ request: WireIntelligenceRequest) {
        guard !peerIsGuest, grantedScope >= .approve, session != nil else { return }  // N1
        send(.intelligenceRequest(request))
    }

    /// Whether this live connection's `Hello` advertised `canHoldVaultEntries` (vault plan §6.1); read by
    /// `SyncHost.clientAdvertisesVaultEntries`. False once the connection has closed.
    var advertisesVaultEntries: Bool { session != nil && !closed && clientHoldsVaultEntries }

    /// Mirror a rotated credential back to this device (HYDRANGEA_RUNNER §6), sealed to that
    /// device's own sealing key — the cloud analogue of `syncClaudeLoginBack`. Approve scope,
    /// same as the need push. Called by `SyncHost` when the runner's credential changed.
    func deliverCredentialUpdate(_ envelope: SealedCredentialEnvelope) {
        guard !peerIsGuest, grantedScope >= .approve, session != nil else { return }  // N1
        // Vault plan §6.1: no vault record is sent to a client that did not advertise `canHoldVaultEntries`.
        var envelope = envelope
        if !clientHoldsVaultEntries, envelope.records.contains(where: { $0.kind.isVaultEntry }) {
            let records = envelope.records.filter { !$0.kind.isVaultEntry }
            guard !records.isEmpty else { return }
            envelope = SealedCredentialEnvelope(records: records)
        }
        send(.credentialUpdate(envelope))
    }

    /// Push mesh-wide credential deletions at this device (`HostMsg.credentialRevoked`) — the
    /// post-hello convergence push and the fan-out when a deletion lands. Approve scope, same
    /// as `credentialUpdate` (it names kinds and stamps, never secret bytes, but it *acts* on
    /// the receiver's stores).
    func deliverCredentialRevocation(_ tombstones: [CredentialTombstone]) {
        guard !peerIsGuest, grantedScope >= .approve, session != nil, !tombstones.isEmpty
        else { return }  // N1
        // Vault plan §6.1: no vault tombstone is sent to a client that did not advertise `canHoldVaultEntries`.
        let sent = clientHoldsVaultEntries ? tombstones : tombstones.filter { !$0.kind.isVaultEntry }
        guard !sent.isEmpty else { return }
        sendUnsolicited(.credentialRevoked(sent))
    }

    /// Push the host's per-provider auth state (remote agent sign-in) — the wire projection of
    /// Settings ▸ Agents, so the device's Agent Accounts UI stays truthful. Any scope: it
    /// carries install/auth flags and an account label, never secret bytes. Called by
    /// `SyncHost` after registration and on every change.
    func deliverAgentAuthStatus(_ statuses: [WireProviderAuthStatus]) {
        // Never to a guest (N1): the statuses name the user's provider accounts.
        guard !peerIsGuest, session != nil else { return }
        sendUnsolicited(.agentAuthStatus(statuses))
    }

    /// Push the current mesh roster to this client (mesh "join"), when membership changed while it
    /// was connected. A no-op for a client that didn't advertise `canSyncRoster` (it stays on the
    /// display-only `listPeers` path). Called by `SyncHost` fanout. Filtered for this recipient
    /// (`MeshRosterFilter`), which is why it reads the store and is async.
    func deliverMeshRoster(_ push: MeshRosterPush) async {
        guard clientSyncsRoster, session != nil else { return }
        let filtered = await rosterForPeer(push)
        guard session != nil, !closed else { return }
        send(.meshRoster(filtered))
    }

    /// `push` as this connection's peer may receive it (tenancy plan §3.5, rules 4 and 7; §7.1),
    /// keyed on the peer's pin and the `canEnforceGuests` bit its hello advertised (G5). Unchanged
    /// when the push holds no guest and the peer is not one.
    private func rosterForPeer(_ push: MeshRosterPush) async -> MeshRosterPush {
        MeshRosterFilter.outbound(
            push, to: deviceID, recipient: await store.device(deviceID),
            recipientEnforcesGuests: clientEnforcesGuests)
    }

    private func isPartialDelta(_ event: AgentEvent) -> Bool {
        switch event.kind {
        case .toolCallInputDelta: return true
        case .assistantText(let c), .thinking(let c): return c.isPartial
        default: return false
        }
    }

    // MARK: - Sealing

    private var appMessagePeer: SyncAppMessagePeer {
        SyncAppMessagePeer(
            deviceID: deviceID,
            deviceName: deviceName,
            grantedScope: grantedScope)
    }

    /// App events are the outbound half of the same control-scope channel as `.appRequest`, so
    /// they carry the same two gates: the capability bit negotiated for *this* connection, and
    /// `.control` scope. An observation-scope peer never opens the stream — otherwise a viewer
    /// that is refused every inbound app request would still receive the app's outbound ones.
    private func startAppEventStreamIfNegotiated() {
        // Never for a guest (tenancy plan §7.1, table C).
        guard !peerIsGuest, clientRoutesAppMessages, grantedScope >= .control else { return }
        let stream = bridge.appEvents(for: appMessagePeer)
        appEventTask = Task { [weak self] in
            for await message in stream {
                guard !Task.isCancelled else { return }
                await self?.deliverAppEvent(message)
            }
        }
    }

    private func deliverAppEvent(_ message: SyncAppMessage) {
        guard SyncAppMessage.isValidNamespace(message.namespace) else { return }
        send(.appEvent(namespace: message.namespace, body: message.body))
    }

    private func makeLiveViewMux() -> LiveViewMux {
        let bridge = self.bridge
        let transport = self.transport
        let muxChannel = self.muxChannel
        // Tenancy plan §7.1, table D: a guest's open is refused before the bridge unless the
        // namespace is admitted by name (none in T3). `dispatch` refuses it first (G2); this is
        // the backstop for any path that reaches the mux.
        let isGuest = peerIsGuest
        let guestGrant = peerGrant
        return LiveViewMux(
            peer: appMessagePeer,
            // The mux re-reads this at every tick, so a relay→direct upgrade (or a failback)
            // re-tiers open views without anyone owning `onPathChanged`.
            transport: { muxChannel?.activePath ?? transport },
            opener: { request, sink in
                if isGuest,
                    !GuestServingPolicy.admitsLiveView(namespace: request.namespace, grant: guestGrant)
                {
                    throw LiveViewTerminated(reason: .forbidden)
                }
                return try await bridge.openLiveView(request, sink: sink)
            },
            send: { [weak self] message in await self?.sendLiveViewMessage(message) })
    }

    private func sendLiveViewMessage(_ message: HostMsg) {
        guard !closed else { return }
        send(message)
    }

    /// A `view*` verb on a connection that never negotiated live views is a client bug, answered
    /// once per verb rather than silently dropped.
    @discardableResult
    private func requireLiveViews() -> LiveViewMux? {
        guard let liveViews else {
            send(.error(WireError(code: .unsupported, message: "live views not negotiated")))
            return nil
        }
        return liveViews
    }

    private func send(_ msg: HostMsg) {
        _ = sendChecked(msg)
    }

    /// `send`, telling the caller when the frame was refused for being over the frame cap — the
    /// one outcome a reply-producing caller can still answer differently (heads: `unavailable`).
    /// The cap is checked before sealing: a receiver closes the connection on an oversize length
    /// prefix (build 1025: a 17.56 MB heads reply reset every inbound link seconds after its
    /// welcome), and sealing advances the Noise nonce, so a frame cannot be sealed and dropped.
    ///
    /// `encoded`, when a caller already holds it, is the encoding of `outboundMessage(msg)` under
    /// this connection's own encoder settings (`measureConnectPush` hands it over only when they
    /// are the ones it measured with): it is sealed as it is instead of encoding the message
    /// again. The seal, its nonce and the cap check are the same either way, and one frame is
    /// sealed once.
    private func sendChecked(_ msg: HostMsg, encoded: Data? = nil) -> SendOutcome {
        guard let session, !shedForBacklog else { return .notSent }
        let frame: Data
        do {
            let plaintext = try encoded ?? encodeTally.encode(
                outboundMessage(msg), wireDialect: wireDialect,
                options: clientReceivesByteStrings ? .dataAsByteString : [])
            frame = try session.seal(
                plaintext: plaintext, kind: "", maxFrameSize: WireFraming.maxFrameSize)
        } catch let refused as WireFraming.OutboundFrameTooLarge {
            let named = WireFraming.OutboundFrameTooLarge(
                kind: Self.kindName(msg), size: refused.size, limit: refused.limit)
            if let line = frameSizeMonitor.noteRefusal(named) {
                logFrameSize("\(line)\(Self.headsFrameDetail(msg)) for \(logPeer)")
            }
            return .refusedOverCap
        } catch is WithheldApprovalNotSent {
            return .notSent  // logged by `outboundMessage`
        } catch {
            noteRefusedSend(msg, error)
            return .notSent
        }
        if frame.count > WireFraming.largeFrameNoticeSize,
           let line = try? frameSizeMonitor.admit(kind: Self.kindName(msg), size: frame.count)
        {
            logFrameSize("\(line)\(Self.headsFrameDetail(msg)) for \(logPeer)")
        }
        // Control admission: this frame (length prefix included) must fit under the full peer and
        // process limits. Otherwise it is dropped and the connection shed, which keeps the cap
        // strict; the client reconnects and resyncs.
        let framed = frame.count + Self.lengthPrefixBytes
        if !account.admitsControl(framed) {
            queuedBytesByKind[Self.kindName(msg), default: 0] += framed
            let peerOver = framed > budget.peerLimit - account.charged
            shed(
                backlog: connection.outboundBacklogBytes ?? 0,
                reason: peerOver
                    ? "peer budget \(budget.peerLimit / Self.mebibyte) MiB"
                    : "process budget \(budget.processLimit / Self.mebibyte) MiB")
            return .notSent
        }
        connection.send(frame)
        framedBytesQueued += framed
        guard let backlog = connection.outboundBacklogBytes else { return .sent }
        bytesSentSinceSample += frame.count
        if backlog > backlogWatchFloor {
            queuedBytesByKind[Self.kindName(msg), default: 0] += frame.count
        }
        noteBacklog(backlog)
        return .sent
    }

    enum SendOutcome: Equatable {
        case sent
        /// No session yet, the connection is shed, or encoding failed.
        case notSent
        /// Over `WireFraming.maxFrameSize`: never sealed, the connection untouched.
        case refusedOverCap
    }

    /// Large-frame and refused-frame lines (kind and size, never payloads), rate-limited per kind.
    private var frameSizeMonitor = OutboundFrameSizeMonitor()
    /// The last frame-size line this connection logged. Read by tests.
    private(set) var lastFrameSizeLine: String?

    private func logFrameSize(_ line: String) {
        lastFrameSizeLine = line
        backlogLog.notice("\(line, privacy: .public)")
    }

    // MARK: - Outbound backpressure

    /// Bytes handed to this connection's transport and not yet written, or nil when the channel
    /// cannot tell (it then gets no backpressure at all).
    nonisolated var outboundBacklogBytes: Int? { connection.outboundBacklogBytes }

    /// The bulk streams' gate (lane frames, transcript fetches): returns at once while the
    /// backlog is under the high-water mark, else parks until it is back at the low-water mark,
    /// then resumes one stream per release and one more after each backlog sample that finds it
    /// still under the high-water mark (`resumeNextCapacityWaiter`), or on the backlog watch's
    /// next tick when nothing else woke one since its last.
    /// False once the connection is closing, and the caller stops streaming. The shard fetch's
    /// ack window plays this part for shards, so they do not come through here.
    func waitForOutboundCapacity() async -> Bool {
        guard !outboundBulkIsPaused() else {
            return await withCheckedContinuation { capacityWaiters.append($0) }
        }
        return !(closed || shedForBacklog)
    }

    /// Takes a fresh sample and answers whether bulk streams are held (or the connection is
    /// going, which holds them for good).
    private func outboundBulkIsPaused() -> Bool {
        if closed || shedForBacklog { return false }
        if let backlog = connection.outboundBacklogBytes { noteBacklog(backlog) }
        return bulkPaused && !shedForBacklog
    }

    /// One backlog sample, after a send or on the watch's tick: tracks progress, engages or
    /// releases the bulk streams' pause, and closes a connection that is past the limit and
    /// stuck, past the hard ceiling, or paused with nothing written for `bulkNoProgressDeadline`.
    /// `wakesNext`: a sample taken after a send (or by a stream asking for capacity) may wake the
    /// next parked stream; the watch's own sample wakes one only on the release itself (its tick
    /// wakes one more when nothing did since the last tick: `backlogWatchTick`).
    private func noteBacklog(_ backlog: Int, wakesNext: Bool = true) {
        guard !closed, !shedForBacklog else { return }
        var wakeOne = wakesNext
        let written = lastBacklogSample + bytesSentSinceSample - backlog
        lastBacklogSample = backlog
        bytesSentSinceSample = 0
        let now = backpressureNow()
        if backlog == 0 {
            backlogProgressAt = nil
        } else if backlogProgressAt == nil || written > 0 {
            backlogProgressAt = now
        }
        if backlog > outboundBacklogHardLimit {
            shed(backlog: backlog, reason: "past the hard ceiling of \(outboundBacklogHardLimit) bytes")
            return
        }
        if backlog > outboundBacklogLimit {
            if backlogStallSince == nil || written > 0 { backlogStallSince = now }
            if let since = backlogStallSince, since.duration(to: now) >= outboundStallWindow {
                shed(backlog: backlog, reason: "past the limit of \(outboundBacklogLimit) bytes "
                    + "with nothing written for \(outboundStallWindow)")
                return
            }
        } else {
            backlogStallSince = nil
        }
        if !bulkPaused, backlog > bulkHighWater {
            bulkPaused = true
            bulkPausedAt = now
            bulkProgressAt = now
            let line = "back-pressure engaged for \(logPeer): backlog \(backlog) bytes, "
                + "high water \(bulkHighWater)"
            backlogLog.info("\(line, privacy: .public)")
        } else if bulkPaused, backlog <= bulkLowWater {
            bulkPaused = false
            let held = bulkPausedAt.map { $0.duration(to: now) } ?? .zero
            bulkPausedAt = nil
            bulkProgressAt = nil
            let line = "back-pressure released for \(logPeer): backlog \(backlog) bytes, "
                + "held \(held)"
            backlogLog.info("\(line, privacy: .public)")
            wakeOne = true
        } else if bulkPaused {
            // Below the limit the stall rule above never fires, so a pause the transport stopped
            // draining (the peer went, its socket did not say so) held its streams, its backlog
            // and their budget for good (2026-10-28: 22.8 MB for over an hour). Any byte written
            // restarts the deadline; a slow link that drains keeps its connection.
            if written > 0 { bulkProgressAt = now }
            if let since = bulkProgressAt, since.duration(to: now) >= bulkNoProgressDeadline {
                shed(backlog: backlog, reason: "no progress: bulk streams paused with nothing "
                    + "written for \(bulkNoProgressDeadline)")
                return
            }
        }
        // A release wakes one parked stream, and each later sample, taken after the woken stream
        // sent, wakes the next while the backlog stays under the high-water mark: the streams
        // resume as the backlog allows, not all at once (canary 1027: ~27 lanes of 5 MB bundles
        // at once passed the soft limit by their sum).
        if wakeOne, !bulkPaused, !capacityWaiters.isEmpty { resumeNextCapacityWaiter() }
        if backlog <= backlogWatchFloor {
            queuedBytesByKind.removeAll()
        } else {
            startBacklogWatch()
        }
    }

    /// Samples the channel while the backlog is up, and while a bulk stream is parked: nothing
    /// else wakes a paused stream when the transport drains, notices a stuck link once nothing
    /// more is sent, or wakes the next stream after a woken one that never sends.
    private func startBacklogWatch() {
        guard backlogWatchTask == nil else { return }
        backlogWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.backlogWatchInterval)
                guard !Task.isCancelled, let self, await self.backlogWatchTick() else { return }
            }
        }
    }

    /// Returns whether the watch should keep running.
    private func backlogWatchTick() -> Bool {
        guard !closed, !shedForBacklog, let backlog = connection.outboundBacklogBytes else {
            backlogWatchTask = nil
            return false
        }
        noteBacklog(backlog, wakesNext: false)
        guard !closed, !shedForBacklog else {
            backlogWatchTask = nil
            return false
        }
        // A woken stream that never sends (its heads page was cancelled, its frame refused for
        // size) takes no sample to wake the next: while the backlog is under the high-water mark,
        // a tick with nothing woken since the last one wakes it.
        if !bulkPaused, !capacityWokeSinceTick { resumeNextCapacityWaiter() }
        capacityWokeSinceTick = false
        guard backlog > backlogWatchFloor || bulkPaused || !capacityWaiters.isEmpty else {
            backlogWatchTask = nil
            return false
        }
        return true
    }

    private func resumeCapacityWaiters(_ value: Bool) {
        let waiters = capacityWaiters
        capacityWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: value) }
    }

    /// A parked bulk stream was woken since the backlog watch's last tick, which then wakes none.
    private var capacityWokeSinceTick = false

    /// Wakes the longest-parked bulk stream. The next one wakes on a later backlog sample (the
    /// woken stream's own send takes one) or the watch's next tick, so the backlog is read again
    /// before each wake.
    private func resumeNextCapacityWaiter() {
        guard !capacityWaiters.isEmpty else { return }
        capacityWokeSinceTick = true
        capacityWaiters.removeFirst().resume(returning: true)
    }

    /// The last resort: nothing after this is sealed or queued, and the close drops what is
    /// queued. Logs one line with the reason and what filled the queue.
    private func shed(backlog: Int, reason: String) {
        shedForBacklog = true
        let line = "closing \(logPeer) as a slow consumer, \(reason): backlog \(backlog) bytes; "
            + "sent since it was last at \(backlogWatchFloor) bytes: \(Self.tally(queuedBytesByKind))"
        lastShedLine = line
        backlogLog.notice("\(line, privacy: .public)")
        resumeCapacityWaiters(false)
        Task { await self.close() }
    }

    /// Who this connection is, for the backpressure log lines: the device ID's short
    /// fingerprint (16 hex characters of a public-key hash) and the transport's description.
    private var logPeer: String {
        "\(deviceID.prefix(16)) (\(connection.peerDescription))"
    }

    /// A message's case name, for the per-kind byte tally. This is the Swift case name the log
    /// lines and counters have always carried, read from the wire tag switch (a `Mirror` walk
    /// allocated on every send): the v2 tags are the case names, bar one, whose frozen wire
    /// discriminator is the older `transcriptComplete`. `ConnectionHandlerEncodeCountTests` pins
    /// this against the reflected name for every message kind in the ABI corpus.
    static func kindName(_ msg: HostMsg) -> String {
        let tag = ProtocolJSON.tag(of: msg, wireDialect: .v2)
        return tag == "transcriptComplete" ? "transcriptFetchComplete" : tag
    }

    /// `kind=bytes` pairs, largest first (ties by name, so the line is stable).
    static func tally(_ bytesByKind: [String: Int]) -> String {
        guard !bytesByKind.isEmpty else { return "nothing" }
        return bytesByKind.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    /// The shed line this connection logged, if it was shed. Read by tests.
    private(set) var lastShedLine: String?

    /// Whether earlier frames are still queued deep enough that a wholesale snapshot should wait.
    private var outboundIsBehind: Bool {
        (connection.outboundBacklogBytes ?? 0) > Self.snapshotDeferBacklogBytes
    }

    /// Send a wholesale snapshot now, or, while the link is behind, owe one current copy instead
    /// of queueing this one behind the backlog. `immediate` (an explicit `listSessions`) sends
    /// this copy now whatever the backlog, and settles anything owed of its kind.
    private func sendSnapshot(_ kind: WholesaleSnapshot, _ message: HostMsg, immediate: Bool = false) {
        snapshotRevisions[kind, default: 0] += 1
        // A fan-out copy is unsolicited, so it also waits on the connect push cap.
        if immediate || (!outboundIsBehind && connectCapAdmits(message)) {
            owedSnapshots.remove(kind)  // this copy is newer than any owed one
            send(message)
            return
        }
        owedSnapshots.insert(kind)
        guard snapshotFlushTask == nil else { return }
        snapshotFlushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.snapshotFlushInterval)
                guard let self, await self.flushOwedSnapshots() else { return }
            }
        }
    }

    /// Send what `sendSnapshot` owes once the backlog has drained, each re-read from the bridge so
    /// it is at least as new as any `sessionUpdated` sent while it waited (a stale list would undo
    /// those on the client). Returns whether the flush loop should keep waiting.
    private func flushOwedSnapshots() async -> Bool {
        guard !closed, !owedSnapshots.isEmpty else {
            snapshotFlushTask = nil
            return false
        }
        guard !outboundIsBehind, !connectCapHolding else { return true }
        for kind in WholesaleSnapshot.allCases where owedSnapshots.contains(kind) {
            let revision = snapshotRevisions[kind]
            let message: HostMsg
            // The re-read passes the same guest filter as a reply or a fan-out copy (tenancy plan
            // §7.1, table B, critic): a guest that drains slowly must not force the whole list.
            switch kind {
            case .sessionList:
                message = .sessionList(await sessionListForPeer(await bridge.sessionSummaries()))
            case .dashboard:
                message = .dashboard(await dashboardForPeer(await bridge.dashboardSnapshot()))
            }
            // A snapshot sent or owed during the read supersedes this copy; one the connect cap
            // refuses stays owed.
            guard !closed, snapshotRevisions[kind] == revision, owedSnapshots.contains(kind),
                connectCapAdmits(message)
            else { continue }
            owedSnapshots.remove(kind)
            send(message)
        }
        if owedSnapshots.isEmpty || closed {
            snapshotFlushTask = nil
            return false
        }
        return true
    }

    /// Every frame this connection sends is built here (`sendChecked`, and `connectPushSize`
    /// measuring one). Display content nested past the wire's limit is bounded for every message
    /// kind (`HostMsg.boundingDisplayContent`), so one deep tool result no longer makes its batch,
    /// snapshot or transcript chunk unencodable; an approval too deep to offer unaltered is
    /// withheld: its `approvalRequested` throws `WithheldApprovalNotSent` (logged here, and not sent).
    private func outboundMessage(_ original: HostMsg) throws -> HostMsg {
        if let withheld = original.withheldApproval() {
            noteWithheldApproval(withheld, kind: Self.kindName(original))
            throw WithheldApprovalNotSent()
        }
        let stepped = clientReceivesStepEvents
            ? original : Self.downconvertingStepEvents(in: original)
        let (message, report) = stepped.boundingDisplayContent()
        if !report.isEmpty { noteDisplayBounding(report, of: message) }
        guard !clientServesUnifiedProjection else { return message }
        switch message {
        case .sessionList(let summaries): return .sessionList(summaries.map(downconvertQueued))
        case .snapshot(let snapshot):
            return .snapshot(SessionSnapshot(
                summary: downconvertQueued(snapshot.summary), recentEvents: snapshot.recentEvents,
                pendingApprovals: snapshot.pendingApprovals, cursor: snapshot.cursor,
                toolSummaries: snapshot.toolSummaries,
                treePendingApprovals: snapshot.treePendingApprovals))
        case .sessionUpdated(let summary): return .sessionUpdated(downconvertQueued(summary))
        default: return message
        }
    }

    /// An `approvalRequested` withheld by `outboundMessage`; `sendChecked` answers `.notSent`.
    private struct WithheldApprovalNotSent: Error {}

    /// Refused sends, withheld approvals, bounded content and undecodable frames: one line per
    /// distinct kind, subject and reason on this connection, capped (`WireRefusalLog`). Kinds,
    /// ids and reasons only, never content.
    private var refusalLog = WireRefusalLog()
    /// The last such line this connection logged. Read by tests.
    private(set) var lastRefusalLine: String?
    /// How many such lines this connection logged. Read by tests.
    var refusalLineCount: Int { refusalLog.admittedCount }

    private func logRefusal(_ line: String, key: String) {
        guard let admitted = refusalLog.admit(line, key: key) else { return }
        lastRefusalLine = admitted
        backlogLog.notice("\(admitted, privacy: .public)")
    }

    private func noteWithheldApproval(_ withheld: ApprovalRequest.Withheld, kind: String) {
        let subject = WireRefusalLog.subject(session: withheld.sessionID, approval: withheld.id)
        logRefusal(
            "\(logPeer) did not offer an approval (\(kind))\(subject): "
                + ApprovalRequest.withheldReason,
            key: "withheld \(withheld.id.rawValue)")
    }

    private func noteDisplayBounding(_ report: DisplayContentReport, of message: HostMsg) {
        let kind = Self.kindName(message)
        for withheld in report.withheldApprovals { noteWithheldApproval(withheld, kind: kind) }
        for id in report.strippedResolutions {
            logRefusal(
                "\(logPeer) sent the resolution of approval \(id.rawValue) (\(kind)) without its "
                    + "updated input: nested deeper than \(JSONValue.displayNestingLimit) levels",
                key: "stripped \(id.rawValue)")
        }
        if report.replacedSubtrees > 0 {
            let subject = message.refusalSubject
            logRefusal(
                "\(logPeer) sent \(kind)\(subject) with content nested deeper than "
                    + "\(JSONValue.displayNestingLimit) levels shown as text",
                key: "bounded \(kind)\(subject)")
        }
        if report.reducedPrivateResults > 0 {
            let subject = message.refusalSubject
            logRefusal(
                "\(logPeer) sent \(kind)\(subject) with \(report.reducedPrivateResults) private tool "
                    + "result(s) reduced to their outcome",
                key: "private \(kind)\(subject)")
        }
        if report.reducedPrivateCallInputs > 0 {
            let subject = message.refusalSubject
            logRefusal(
                "\(logPeer) sent \(kind)\(subject) with \(report.reducedPrivateCallInputs) private tool "
                    + "call input(s) reduced to the tool name",
                key: "private input \(kind)\(subject)")
        }
    }

    /// `sendChecked`'s encode or seal failure, other than the frame cap and a withheld approval.
    private func noteRefusedSend(_ msg: HostMsg, _ error: any Error) {
        let kind = Self.kindName(msg)
        let subject = msg.refusalSubject
        let reason = WireRefusalLog.encodeReason(error)
        logRefusal(
            "\(logPeer) did not send \(kind)\(subject): \(reason); the message was dropped",
            key: "send \(kind)\(subject) \(reason)")
    }

    /// An inbound frame that did not open or decode (answered `malformed`).
    private func noteUndecodableFrame(_ error: any Error) {
        let reason = WireRefusalLog.decodeReason(error)
        logRefusal(
            "\(logPeer) sent a frame this host could not decode: \(reason); answered malformed",
            key: "decode \(reason)")
    }

    /// The A4 step-marker gate for a client that did not advertise `canReceiveStepEvents`: every
    /// message that carries transcript events (a live `events` batch, a subscribe `snapshot`'s
    /// `recentEvents`, a mirror fetch's `transcriptChunk`) has its `stepStarted`/`stepCompleted`
    /// events downconverted to `raw` at the same seq (`AgentEvent.downconvertingStepBoundary`).
    /// An older decoder throws on the new tags and so would reject the whole frame. They are not
    /// dropped: `TranscriptMirrorStore.append` accepts only a seq-contiguous run and stops at the
    /// first hole, so a dropped seq would stall the peer's mirror at that event for good, and a
    /// fetch's `throughSeq` would name an event the peer never got. Every outbound frame passes
    /// through `outboundMessage`, so no send site can bypass this.
    static func downconvertingStepEvents(in message: HostMsg) -> HostMsg {
        func convert(_ events: [AgentEvent]) -> [AgentEvent]? {
            guard events.contains(where: { $0.kind.isStepBoundary }) else { return nil }
            return events.map { $0.downconvertingStepBoundary() }
        }
        switch message {
        case .events(let batch):
            guard let events = convert(batch.events) else { return message }
            return .events(EventBatch(sessionID: batch.sessionID, events: events))
        case .snapshot(let snapshot):
            guard let events = convert(snapshot.recentEvents) else { return message }
            return .snapshot(SessionSnapshot(
                summary: snapshot.summary, recentEvents: events,
                pendingApprovals: snapshot.pendingApprovals, cursor: snapshot.cursor,
                toolSummaries: snapshot.toolSummaries,
                treePendingApprovals: snapshot.treePendingApprovals))
        case .transcriptChunk(let chunk):
            guard let events = convert(chunk.events) else { return message }
            return .transcriptChunk(TranscriptChunk(
                requestID: chunk.requestID, sessionID: chunk.sessionID,
                batchIndex: chunk.batchIndex, events: events))
        default:
            return message
        }
    }

    /// `.queued` is newer than the pre-queued dialect, so a client that predates the case sees the
    /// nearest truthful older status instead. Every other field is carried by
    /// `SessionSummary.withStatus` — this transport must not enumerate summary fields itself.
    private func downconvertQueued(_ summary: WireSessionSummary) -> WireSessionSummary {
        guard summary.status == .queued else { return summary }
        return summary.withStatus(.running)
    }
    private func sendIfPossible(_ msg: HostMsg) { send(msg) }

    private func open(_ frame: Data) throws -> ClientMsg {
        guard let session else { throw WireError(code: .malformed, message: "no session") }
        return try session.open(ClientMsg.self, from: frame)
    }
}

// MARK: - Guest serving (tenancy plan §7.1, part T-A)

extension ConnectionHandler {
    /// The guest verdict for one inbound message (table A).
    private enum GuestInboundVerdict {
        /// Served by its arm in `dispatch` as for a member; any guest filter is applied where the answer is built
        /// (`sessionListForPeer`, `dashboardForPeer`, `mayReceiveCast`).
        case serve
        /// Refused: `answers` are sent in order (none: dropped silently), and G2 is logged under `verb` unless `logs`
        /// is false.
        case refuse(verb: String, reason: String, answers: [HostMsg], logs: Bool)
        /// A credential provision from a guest: dropped, logged G9 with its record count.
        case dropCredentialRecords(Int)
    }

    private static let guestNotVisible = "not visible to this guest"
    /// T4: the message of a refused `fetchDiff`, on the member path (`dispatch(_:)`) and in `guestVerdict(for:)`. The request
    /// carries no id, so `PeerClient` tells a diff refusal from a refused `.subscribe` (same code and session, message
    /// "no such session") by this string alone; the bytes must not change without changing that match.
    package static let noDiffMessage = "no diff for session"
    private static let guestNotOnThisBuild = "not available to guests on this build"
    private static let guestMemberOnly = "member-only"
    private static let guestRosterOnly = "a guest's roster already names the Macs it may dial"
    private static let guestDurability = "durability is not served to guests"
    private static let guestLanes = "lanes are not served to guests"
    private static let guestBridge = "bridging is not served to guests"
    private static let guestLiveView = "live view not admitted for guests"
    private static let guestPairing = "only the user's own devices admit devices"
    private static let guestCredentials = "credentials from a guest are refused"
    private static let guestGlance = "the glance is the whole mesh's aggregate"
    private static let guestRoster = "a guest never introduces"
    private static let guestStarts = "guest starts are not accepted on this build"
    /// The most distinct verbs one connection counts for G2 (a guest can name any number of live-view namespaces).
    private static let guestRefusalVerbLimit = 128

    /// Table A as one exhaustive switch over `ClientMsg`, with no `default`: a case added later does not compile until
    /// it has a guest rule. Runs before the message's arm, so nothing a refusal answers ever reaches the bridge.
    private func guestVerdict(for msg: ClientMsg) async -> GuestInboundVerdict {
        let verb = Self.verbName(msg)
        func refuse(
            _ reason: String, _ answers: [HostMsg] = [], logs: Bool = true
        ) -> GuestInboundVerdict {
            .refuse(verb: verb, reason: reason, answers: answers, logs: logs)
        }
        func unauthorized(_ message: String, _ sessionID: SessionID? = nil) -> HostMsg {
            .error(WireError(code: .unauthorized, message: message, sessionID: sessionID))
        }
        switch msg {
        // Unchanged for a guest.
        case .hello, .ping, .unsubscribe, .addressUpdate, .directOffer, .directSelect:
            return .serve
        // Served through the guest filter where they are answered.
        case .listSessions, .listDashboard, .castSubscribe:
            return .serve
        // Inert: a guest has no open view, since every `viewOpen` is refused below.
        case .viewUpdate, .viewInput, .viewAck, .viewClose:
            return .serve
        // `mesh.view` and a visible session; existence is not disclosed.
        case .subscribe(let sub):
            guard await guestMayView(sessionID: sub.sessionID) else {
                return refuse(Self.guestNotVisible, [.error(WireError(
                    code: .unknownSession, message: "no such session", sessionID: sub.sessionID))])
            }
            return .serve
        case .fetchDiff(let id):
            guard await guestMayView(sessionID: id) else {
                return refuse(Self.guestNotVisible, [.error(WireError(
                    code: .unknownSession, message: Self.noDiffMessage, sessionID: id))])
            }
            return .serve
        case .fetchTranscript(let req):
            // Any mirrored session included: only this host's own visible sessions are served.
            guard await guestMayView(sessionID: req.sessionID) else {
                return refuse(Self.guestNotVisible, [.transcriptUnavailable(TranscriptUnavailable(
                    requestID: req.requestID, sessionID: req.sessionID, reason: .notHeld))])
            }
            return .serve
        case .listPeers:
            return refuse(Self.guestRosterOnly, [.peerList([])])
        // T5 opens these for `mesh.dispatch` on sessions the guest started.
        case .approvalRespond:
            return refuse(Self.guestNotOnThisBuild, [unauthorized(Self.guestNotOnThisBuild)])
        case .sendInput(let id, _), .interrupt(let id, _):
            return refuse(Self.guestNotOnThisBuild, [unauthorized(Self.guestNotOnThisBuild, id)])
        case .startChat(let request), .startChatDirect(let request):
            if let requestID = request.requestID {
                return refuse(Self.guestStarts, [.chatStarted(WireChatStarted(
                    requestID: requestID, error: Self.guestStarts))])
            }
            return refuse(Self.guestStarts, [unauthorized(Self.guestStarts)])
        // Member-only session control; no T wave opens these.
        case .skipToolCall(let id, _), .revert(let id, _), .stopBackgroundWatches(let id),
             .releaseLocks(let id), .resolveProcessStall(let id, _, _), .renameSession(let id, _),
             .setFavorite(let id, _), .setArchived(let id, _), .markSessionDone(let id),
             .deleteSession(let id), .integrate(let id, _), .discard(let id),
             .setSessionModel(let id, _), .setSessionEffort(let id, _),
             .setSessionIntelligence(let id, _), .setSessionAuto(let id, _),
             .setSessionAutoShip(let id, _), .setSessionShipBranch(let id, _),
             .cancelQueuedMessage(let id, _):
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly, id)])
        case .composerTyping(let typing):
            return refuse(
                Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly, typing.sessionID)])
        case .previewIntelligence(let request):
            return refuse(Self.guestMemberOnly, [.intelligencePreview(WireIntelligencePreview(
                requestID: request.requestID, purpose: nil, routes: [],
                error: Self.guestMemberOnly))])
        case .captureTodo, .dispatchTodo, .setTodoStatus, .deleteTodo:
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly)])
        case .createProject(let request):
            return refuse(Self.guestMemberOnly, [.projectCreated(WireProjectCreated(
                requestID: request.requestID, error: "not available to guests"))])
        // Checked before `requireTransferPeer`, which reads the declared kind.
        case .transferOffer, .transferChunk, .transferCommit, .transferCancel:
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly)])
        case .requestSessionTransfer(let id, _):
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly, id)])
        // Durability (decision 15): an empty heads reply settles the fetch as "holds nothing".
        case .fetchHydrangeaHeads(let req):
            return refuse(Self.guestDurability, [.hydrangeaHeads(HydrangeaHeadsReply(
                requestID: req.requestID, heads: []))])
        case .fetchHydrangeaManifests(let req):
            return refuse(
                Self.guestDurability,
                req.ids.prefix(HydrangeaBlobsFetch.maxManifestIDs).map {
                    HostMsg.hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                        requestID: req.requestID, id: $0, reason: .notHeld))
                })
        case .fetchHydrangeaShards(let req):
            return refuse(
                Self.guestDurability,
                req.ids.prefix(HydrangeaBlobsFetch.maxShardIDs).map {
                    HostMsg.hydrangeaShardUnavailable(HydrangeaBlobUnavailable(
                        requestID: req.requestID, id: $0, reason: .notHeld))
                })
        case .hydrangeaShardAck:
            return refuse(Self.guestDurability)
        case .hydrangeaLockAcquire(let req), .hydrangeaLockRelease(let req):
            return refuse(Self.guestMemberOnly, [.hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: req.requestID, projectUUID: req.projectUUID,
                domainRef: req.domainRef, sessionID: req.sessionID, outcome: .refused))])
        case .hydrangeaLockTryAcquire(let req):
            return refuse(Self.guestMemberOnly, [.hydrangeaLockTryDecision(HydrangeaLockTryDecision(
                requestID: req.requestID, projectUUID: req.projectUUID,
                domainRef: req.domainRef, sessionID: req.sessionID,
                granted: [], denied: [], refusal: .notPermitted))])
        // Lanes (§3.5 item 6), every subject: `.session`, `.projectRoot` and `.lease` alike.
        case .laneFollow(let request):
            return refuse(
                Self.guestLanes,
                request.stop ? [] : [.laneFrame(LaneFrame(
                    subject: request.subject, epoch: 0, frameSeq: 0,
                    end: LaneEnd(reason: .notDesignated)))])
        case .laneAck, .laneRoleSwitch:
            return refuse(Self.guestLanes)
        // Bridged direct (plan §3.4): a bridge forwards only for the user's own devices, and a
        // target accepts a bridged leg only on a session of its own devices.
        case .bridgeOffer(let offer):
            return refuse(Self.guestBridge, [.bridgeOfferReply(BridgeOfferReply(
                token: offer.token, accepted: false, reason: Self.guestBridge))])
        case .bridgeOpen(let open):
            return refuse(Self.guestBridge, [.bridgeClosed(BridgeClose(
                streamID: open.streamID, reason: .refused))])
        case .bridgeData, .bridgeClose:
            return refuse(Self.guestBridge, logs: false)
        // Table D: nothing is admitted in T3.
        case .viewOpen(let open):
            if GuestServingPolicy.admitsLiveView(namespace: open.namespace, grant: peerGrant) {
                return .serve
            }
            return .refuse(
                verb: "view \(String(open.namespace.prefix(SyncAppMessage.namespaceByteLimit)))",
                reason: Self.guestLiveView,
                answers: open.viewID.isEmpty
                    ? [] : [.viewClosed(LiveViewClosed(viewID: open.viewID, reason: .forbidden))],
                logs: true)
        case .requestPairingCode, .cancelPairingCode, .respondMacPair:
            return refuse(Self.guestPairing, [unauthorized(Self.guestPairing)])
        // Track S: credentials from a guest sender are refused (T6 revisits the manifest for
        // `credentials.receive`).
        case .credentialManifest, .credentialRevoke:
            return refuse(Self.guestCredentials)
        case .credentialProvision(let envelope):
            return .dropCredentialRecords(envelope.records.count)
        case .agentLoginBegin, .agentLoginCallback, .agentLoginCancel:
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly)])
        case .appRequest, .updateSettings:
            return refuse(Self.guestMemberOnly, [unauthorized(Self.guestMemberOnly)])
        case .registerLiveActivity, .endLiveActivity, .registerPushToStartToken, .setForeground:
            return refuse(Self.guestGlance)
        // A guest is never enrolled, so it has no request to answer.
        case .intelligenceResult:
            return refuse("never enrolled", logs: false)
        // `MeshRosterMerge.apply` ignores a guest sender too (rule 1); dropped before the bridge.
        case .meshRoster:
            return refuse(Self.guestRoster)
        }
    }

    /// Table B as one exhaustive switch over `HostBroadcast`, with no `default`: the broadcast as this guest may
    /// receive it, or nil for never. The `deliver` arm it falls into then applies its own gates as for a member.
    ///
    /// `SyncHost.fanout` delivers to connections one after another, so this runs on every member's path (T3,
    /// finding 4): it never asks the bridge for the session list, and asks for the project keys at most once (when this
    /// connection holds none, or the dashboard's project set changed). Visibility comes from the summary in hand and
    /// the per-connection `guestVisibleSessions`; a session whose visibility is unknown is not sent, and is looked up
    /// off this path by `scheduleGuestVisibilityRefresh`.
    private func guestBroadcast(_ broadcast: HostBroadcast) async -> HostBroadcast? {
        // T4: while the project keys are known to be old (a changed project set, `guestKeysStale`), the guest is sent
        // nothing that depends on them (`guestBroadcastWhileKeysStale`); a dashboard still reports its project set.
        if guestKeysStale {
            if case .dashboard(let snapshot) = broadcast { await noteGuestProjectSet(snapshot) }
            return guestBroadcastWhileKeysStale(broadcast)
        }
        switch broadcast {
        // Only for subscriptions, which exist only for visible sessions (the `subscribe` verdict), and never by the
        // tree path (`clientServesTreeApprovals` is false for a guest).
        case .events, .toolSummaries, .approvalRequested:
            return broadcast
        case .sessionUpdated(let summary):
            guard peerGrant?.holds(.meshView) == true else { return nil }
            let keys = await cachedGuestProjectKeys()
            let visibleNow = isGuestVisible(summary, projectKeys: keys)
            if guestVisibleSessions[summary.sessionID] != nil {
                guard visibleNow else {
                    // Moved to another device, or its project left the grant: no longer shown, and an open
                    // subscription to it ends.
                    forgetGuestVisibleSession(summary.sessionID)
                    return nil
                }
                guestVisibleSessions[summary.sessionID] = summary.projectID
                return broadcast
            }
            // Unknown: never sent from here. A granted one is looked up in the host's own list off the fan-out path.
            if visibleNow, !guestHiddenSessionIDs.contains(summary.sessionID) {
                scheduleGuestVisibilityRefresh(for: summary.sessionID)
            }
            return nil
        case .transcriptReverted(let sessionID, _, _):
            return guestVisibleSessions[sessionID] != nil ? broadcast : nil
        case .sessionList(let list):
            guard peerGrant?.holds(.meshView) == true else { return nil }
            return .sessionList(await sessionListForPeer(list))
        case .dashboard(let snapshot):
            await noteGuestProjectSet(snapshot)
            // T4: this very dashboard changed the project set, so the keys it would be filtered by are old.
            if guestKeysStale { return guestBroadcastWhileKeysStale(broadcast) }
            return .dashboard(await dashboardForPeer(snapshot))
        // Table E, per cast, in the `.casts` arm (`mayReceiveCast`).
        case .casts:
            return broadcast
        // Never in T3: `approvalResolved` names no session (T5 revisits); the Mac-pair prompt (N7); the account
        // settings and the Intelligence catalog (N2); durability and lock pushes (N3).
        case .approvalResolved, .macPairRequested, .macPairResolved, .settings,
             .intelligenceCatalog, .hydrangeaHeadAdvanced, .hydrangeaStorageChanged,
             .hydrangeaLockLedgerAdvanced:
            return nil
        }
    }

    /// Whether `summary` may be shown to this guest: its project is granted (`GuestServingPolicy.mayView`) and the
    /// session has not moved to another device.
    private func isGuestVisible(_ summary: WireSessionSummary, projectKeys: [GuestProjectKey]) -> Bool {
        summary.movedTo == nil
            && GuestServingPolicy.mayView(
                projectID: summary.projectID, grant: peerGrant, projectKeys: projectKeys)
    }

    /// "Visible" (tenancy plan §7.1.2): the session is in this host's own `sessionSummaries()` and its project is
    /// granted. A session this host only mirrors is never visible. The inbound verdicts (`subscribe`, `fetchDiff`,
    /// `fetchTranscript`) read the list afresh, since the guest asked; the answer also updates `guestVisibleSessions`.
    private func guestMayView(sessionID: SessionID) async -> Bool {
        guard peerIsGuest, peerGrant?.holds(.meshView) == true else { return false }
        guard let summary = await bridge.sessionSummaries().first(where: { $0.sessionID == sessionID })
        else { return false }
        let visible = isGuestVisible(summary, projectKeys: await cachedGuestProjectKeys())
        if visible {
            guestVisibleSessions[sessionID] = summary.projectID
            guestHiddenSessionIDs.remove(sessionID)
        } else if guestVisibleSessions[sessionID] != nil {
            forgetGuestVisibleSession(sessionID)
        }
        return visible
    }

    /// The one session-list filter: every `sessionList` this connection sends (a reply, a fan-out copy, an owed
    /// re-read) passes it. A member's list is unchanged; a guest's holds its visible sessions, or none without
    /// `mesh.view`. `list` is always the host's own list: the reply and the owed re-read read `sessionSummaries()`,
    /// and every producer of the `sessionList` broadcast sends that same list (the app's `broadcastSessionListChanged`,
    /// the node's `.sessionListChanged`). Rebuilds `guestVisibleSessions` from it, which also ends any subscription to
    /// a session no longer visible.
    private func sessionListForPeer(_ list: [WireSessionSummary]) async -> [WireSessionSummary] {
        guard peerIsGuest else { return list }
        guard peerGrant?.holds(.meshView) == true else { return [] }
        return rebuildGuestVisibility(fromOwnList: list, projectKeys: await cachedGuestProjectKeys())
    }

    /// The one dashboard filter, as `sessionListForPeer` (`GuestServingPolicy.dashboard`).
    private func dashboardForPeer(_ snapshot: DashboardSnapshot) async -> DashboardSnapshot {
        guard peerIsGuest else { return snapshot }
        return GuestServingPolicy.dashboard(
            snapshot, grant: peerGrant, projectKeys: await cachedGuestProjectKeys())
    }

    /// T4: the host's latest project keys for this connection. `SyncHost` reads `bridge.guestProjectKeys()` once for all
    /// guest connections every `guestProjectKeysInterval` and pushes the result (`noteGuestProjectKeys`), so a send or a
    /// broadcast finds them here and reads nothing. The bridge is read here only on a connection that has been pushed no
    /// keys yet (it opened before the host's first read finished), once: in practice the guest's first request. While they
    /// are known to be old (`guestKeysStale`) it answers none: every project-scoped decision then fails closed, and the
    /// answers withheld meanwhile are caught up when the re-read keys arrive.
    private func cachedGuestProjectKeys() async -> [GuestProjectKey] {
        if guestKeysStale {
            guestDashboardOwed = true
            return []
        }
        if let guestProjectKeysCache { return guestProjectKeysCache }
        let keys = await bridge.guestProjectKeys()
        guestProjectKeysCache = keys
        return keys
    }

    /// T4: whether this connection's peer is a guest (`peerIsGuest`); the host's key task reads the bridge only while one is.
    package var servesGuest: Bool { peerIsGuest }

    /// What `noteGuestProjectKeys` did with one push, for the host's single V9 line per pass.
    package struct GuestProjectKeysApplied: Sendable, Equatable {
        /// The connection took the keys: it is a guest, it is open, and no stale mark held them back.
        package var applied = false
        /// The keys differ from the ones it held, by project id and key (a rename alone is not a change).
        package var changed = false
        /// How many keys it held before.
        package var before = 0
        /// How many visible sessions the change dropped from its view.
        package var dropped = 0
    }

    private struct GuestKeyIdentity: Hashable {
        let projectID: String
        let key: String
    }

    /// A key set as sets compare it: by project id and key, in any order; the display name is not part of it.
    private static func guestKeyIdentities(_ keys: [GuestProjectKey]) -> Set<GuestKeyIdentity> {
        Set(keys.map { GuestKeyIdentity(projectID: $0.projectID, key: $0.key) })
    }

    /// Whether a read that started at `readGeneration` ends the stale mark: no request for the generation the mark needs is
    /// still being made (its number is not known yet), and the read started at or after it.
    private func guestKeysSatisfied(by readGeneration: UInt64) -> Bool {
        guestKeysRequestsInFlight == 0 && readGeneration >= guestKeysNeededGeneration
    }

    /// T4: the host's latest keys (`SyncHost`'s task, every `guestProjectKeysInterval` and on request), read by a read that
    /// started at `readGeneration` (`SyncHost.requestGuestProjectKeysRefresh()`'s numbering). The first keys this
    /// connection holds are taken as they are.
    ///
    /// A connection that is not stale takes them whatever the generation. A stale one (`guestKeysStale`) takes them only
    /// if the read started at or after the generation its mark needs; a read that started earlier may predate the project
    /// set change, so it leaves the mark set, sends nothing, shows nothing and replaces nothing (it is remembered only
    /// while the mark's generation is still being requested, `guestKeysDeferred`).
    ///
    /// Taking keys that differ (by project id and key, `guestKeyIdentities`) replaces the cache, re-checks every visible
    /// session against it (an open subscription to one that is no longer visible ends, and the guest is sent a filtered
    /// `sessionList`, V13), clears the hidden set so a session in a newly mapped project is looked up again, and owes the
    /// guest a dashboard (its projects, todos and `repoKey`s are filtered by the keys too): the catch-up `sessionList` and
    /// dashboard follow (`resendGuestSessionList`). A stale period that ends does the same whether or not the keys differ.
    /// Nothing withheld in the meantime is replayed. V9 is logged by the host, once per pass, from the results.
    @discardableResult
    package func noteGuestProjectKeys(
        _ keys: [GuestProjectKey], readGeneration: UInt64
    ) async -> GuestProjectKeysApplied {
        guard peerIsGuest, !closed else { return GuestProjectKeysApplied() }
        if guestKeysStale, !guestKeysSatisfied(by: readGeneration) {
            if guestKeysRequestsInFlight > 0, readGeneration >= (guestKeysDeferred?.generation ?? 0) {
                guestKeysDeferred = (readGeneration, keys)
            }
            return GuestProjectKeysApplied()
        }
        return applyGuestProjectKeys(keys)
    }

    @discardableResult
    private func applyGuestProjectKeys(_ keys: [GuestProjectKey]) -> GuestProjectKeysApplied {
        let wasStale = guestKeysStale
        guestKeysStale = false
        guestKeysDeferred = nil
        let before = guestProjectKeysCache
        // Compared as sets, by id and key: the bridge may list the same keys in another order, and a rename is not a
        // change of what the grant covers.
        let changed = before.map { Self.guestKeyIdentities($0) != Self.guestKeyIdentities(keys) } ?? false
        guestProjectKeysCache = keys
        var result = GuestProjectKeysApplied(
            applied: true, changed: changed, before: before?.count ?? 0, dropped: 0)
        guard changed || wasStale else { return result }
        guestHiddenSessionIDs.removeAll()
        for (sessionID, projectID) in guestVisibleSessions
            where !GuestServingPolicy.mayView(projectID: projectID, grant: peerGrant, projectKeys: keys)
        {
            forgetGuestVisibleSession(sessionID)
            result.dropped += 1
        }
        // The dashboard is filtered by the keys as well: a project the grant no longer covers must leave the guest's
        // dashboard (its row, todos and `repoKey`) even when no visible session of it left the list.
        guestDashboardOwed = true
        scheduleGuestSessionListResend()
        return result
    }

    /// A dashboard is the host's signal that its projects changed (it is broadcast on every add, removal and rename).
    /// When its project set differs from the last one this connection saw, the host is asked to re-read the project keys
    /// now, in its own task (`requestGuestProjectKeysRefresh`; never read here, on the fan-out path). For a guest whose
    /// grant names projects, the connection is stale from this moment (`guestKeysStale`) until `noteGuestProjectKeys`
    /// brings keys read after this request (the generation the request returns, `guestKeysNeededGeneration`): it fails
    /// closed, so a project that has just appeared has no key and is not shown, and a project whose key just changed is not
    /// shown under the old one. It stays stale if the re-read never comes (the host's task is not running); the guest is
    /// then held at nothing, never at the old keys, and the next read clears it.
    private func noteGuestProjectSet(_ snapshot: DashboardSnapshot) async {
        let ids = Set(snapshot.projects.map(\.id.rawValue))
        defer { guestDashboardProjectIDs = ids }
        guard let previous = guestDashboardProjectIDs, previous != ids else { return }
        let scoped = peerGrant?.holds(.meshView) == true && peerGrant?.coversAllProjects != true
        guard scoped else {
            _ = await host?.requestGuestProjectKeysRefresh()
            return
        }
        if !guestKeysStale {
            guestKeysStale = true
            // V14 (a line of this part, not in the plan's list): once per stale period.
            MeshRosterLog.notice(
                "mesh: guest \(GuestServingPolicy.short(deviceID)) view held until its project keys are re-read: "
                    + "the project set changed")
        }
        // Until the host names the generation, no read can end the mark: it needs "any later read" than the ones that
        // may already be on their way here.
        guestKeysRequestsInFlight += 1
        let requested = await host?.requestGuestProjectKeysRefresh()
        guestKeysRequestsInFlight -= 1
        // A host that is gone reads nothing more: the mark is not ended by anything.
        guestKeysNeededGeneration = max(guestKeysNeededGeneration, requested ?? UInt64.max)
        // A read that started after the request may have arrived (deferred) while its number was in flight.
        if guestKeysStale, !closed, let deferred = guestKeysDeferred, guestKeysSatisfied(by: deferred.generation) {
            applyGuestProjectKeys(deferred.keys)
        }
    }

    /// Table B, `guestBroadcast`, for a connection whose project keys are known to be old: the same exhaustive switch over
    /// `HostBroadcast`, with no `default`. Whatever is shown depends on which sessions and projects the keys grant, so it
    /// is withheld (nil) and not replayed: the catch-up `sessionList` and dashboard follow the re-read
    /// (`noteGuestProjectKeys`). Casts depend on the grant alone (`mayReceiveCast`), and the cases a guest never receives
    /// stay refused.
    private func guestBroadcastWhileKeysStale(_ broadcast: HostBroadcast) -> HostBroadcast? {
        switch broadcast {
        // For subscriptions to sessions that were visible by the old keys.
        case .events, .toolSummaries, .approvalRequested:
            return nil
        // Visibility, or whether to look a session up, is decided by the keys.
        case .sessionUpdated, .transcriptReverted:
            return nil
        // Filtered by the keys: the catch-up resend sends the list once they are re-read.
        case .sessionList:
            return nil
        // Filtered by the keys, and `repoKey` is read from them: owed as a dashboard once they are re-read.
        case .dashboard:
            guestDashboardOwed = true
            return nil
        case .casts:
            return broadcast
        // Never, as in `guestBroadcast`.
        case .approvalResolved, .macPairRequested, .macPairResolved, .settings,
             .intelligenceCatalog, .hydrangeaHeadAdvanced, .hydrangeaStorageChanged,
             .hydrangeaLockLedgerAdvanced:
            return nil
        }
    }

    /// Replaces `guestVisibleSessions` and `guestHiddenSessionIDs` from the host's own `list` and returns the visible
    /// part. A subscription to a session that is not visible any more ends here (fail closed).
    private func rebuildGuestVisibility(
        fromOwnList list: [WireSessionSummary], projectKeys keys: [GuestProjectKey]
    ) -> [WireSessionSummary] {
        let visible = list.filter { isGuestVisible($0, projectKeys: keys) }
        guestVisibleSessions = Dictionary(
            visible.map { ($0.sessionID, $0.projectID) }, uniquingKeysWith: { _, latest in latest })
        guestHiddenSessionIDs = Set(list.map(\.sessionID)).subtracting(guestVisibleSessions.keys)
        for sessionID in Array(subscriptions.keys) where guestVisibleSessions[sessionID] == nil {
            subscriptions[sessionID] = nil
        }
        return visible
    }

    /// One session is no longer visible to this guest: it moves to the hidden set and its subscription ends, and (T4) the
    /// guest is sent a filtered `sessionList` so it learns the session left its view (`scheduleGuestSessionListResend`).
    private func forgetGuestVisibleSession(_ sessionID: SessionID) {
        guestVisibleSessions[sessionID] = nil
        guestHiddenSessionIDs.insert(sessionID)
        subscriptions[sessionID] = nil
        guestSessionsLeftView += 1
        scheduleGuestSessionListResend()
    }

    /// T4: the coalesced resend of the guest's filtered `sessionList`, off the fan-out path: one task at a time, one more
    /// pass if another session left meanwhile. Without it a session that stops being visible (a key refresh, a project
    /// set change, a move to another device) would stay in the guest's `MeshPeer.sessions` and its follow would go silent.
    /// (Its state, `guestListResendTask`, `guestListResendAgain` and `guestSessionsLeftView`, is declared with the guest
    /// visibility state at the top of the type: an extension holds no stored properties.)
    private func scheduleGuestSessionListResend() {
        guard !closed else { return }
        guard guestListResendTask == nil else {
            guestListResendAgain = true
            return
        }
        guestListResendTask = Task { [weak self] in
            await self?.resendGuestSessionList()
        }
    }

    /// Reads the host's own list and sends it through the one filter (`sessionListForPeer`, which also rebuilds the
    /// visible and hidden sets), at once, as a `listSessions` reply is sent. While the keys are known to be old
    /// (`guestKeysStale`) it sends nothing: `noteGuestProjectKeys` schedules it again when they are re-read. After the
    /// list it sends the dashboard the guest is owed (`guestDashboardOwed`), filtered by the same keys.
    private func resendGuestSessionList() async {
        defer { guestListResendTask = nil }
        repeat {
            guestListResendAgain = false
            guard !closed, peerIsGuest, peerGrant?.holds(.meshView) == true, !guestKeysStale else { return }
            let own = await bridge.sessionSummaries()
            guard !closed, session != nil, !guestKeysStale else { return }
            let left = guestSessionsLeftView
            guestSessionsLeftView = 0
            let filtered = await sessionListForPeer(own)
            guard !closed, session != nil, !guestKeysStale else { return }
            sendSnapshot(.sessionList, .sessionList(filtered), immediate: true)
            if left > 0 {
                // V13.
                MeshRosterLog.notice(
                    "mesh: guest \(GuestServingPolicy.short(deviceID)) sent a filtered session list: "
                        + "\(left) session(s) left its view")
            }
            if guestDashboardOwed {
                guestDashboardOwed = false
                let snapshot = await dashboardForPeer(await bridge.dashboardSnapshot())
                guard !closed, session != nil, !guestKeysStale else {
                    guestDashboardOwed = true
                    return
                }
                sendSnapshot(.dashboard, .dashboard(snapshot), immediate: true)
            }
        } while guestListResendAgain && !closed
    }

    /// Looks up sessions of unknown visibility in the host's own list, off the fan-out path: one refresh at a time, and
    /// one more if another unknown update arrived meanwhile. A session found visible gets its current summary sent as a
    /// `sessionUpdated`, so a new session in a granted project reaches the guest without a list broadcast. One it does
    /// not find visible is hidden until the next rebuild, so a mirror or a Scratch chat costs one lookup, not one per
    /// update.
    private func scheduleGuestVisibilityRefresh(for sessionID: SessionID) {
        guard !closed, guestVisibilityLookups.insert(sessionID).inserted else { return }
        guard guestVisibilityRefreshTask == nil else {
            guestVisibilityRefreshAgain = true
            return
        }
        guestVisibilityRefreshTask = Task { [weak self] in
            await self?.refreshGuestVisibility()
        }
    }

    private func refreshGuestVisibility() async {
        defer {
            guestVisibilityRefreshTask = nil
            guestVisibilityLookups.removeAll()
        }
        repeat {
            guestVisibilityRefreshAgain = false
            let asked = guestVisibilityLookups
            guard !closed, peerIsGuest, peerGrant?.holds(.meshView) == true else { return }
            let own = await bridge.sessionSummaries()
            let keys = await cachedGuestProjectKeys()
            guard !closed, session != nil else { return }
            let before = Set(guestVisibleSessions.keys)
            for summary in rebuildGuestVisibility(fromOwnList: own, projectKeys: keys)
            where !before.contains(summary.sessionID) {
                send(.sessionUpdated(summary))
            }
            guestHiddenSessionIDs.formUnion(asked.subtracting(guestVisibleSessions.keys))
            guestVisibilityLookups.subtract(asked)
        } while guestVisibilityRefreshAgain && !closed
    }

    /// A `peerList` answer: unchanged for a member that enforces the guest rules; with every guest pin removed for
    /// one that does not (G12, once per connection); empty for a guest.
    private func peerListForPeer(_ peers: [PeerSummary]) async -> [PeerSummary] {
        guard !peerIsGuest else { return [] }
        guard !clientEnforcesGuests else { return peers }
        let guests = Set(await store.all().filter(\.isGuest).map(\.deviceID))
        let kept = peers.filter { !guests.contains($0.deviceID) }
        if kept.count < peers.count, !loggedPeerListWithheld {
            loggedPeerListWithheld = true
            GuestServingPolicy.logPeerListWithheld(
                deviceID: deviceID, count: peers.count - kept.count)
        }
        return kept
    }

    /// Table E for this connection: every channel for a member, the admitted ones for a guest.
    private func mayReceiveCast(channel: String) -> Bool {
        !peerIsGuest || GuestServingPolicy.admitsCastChannel(channel, grant: peerGrant)
    }

    /// G2: the first refusal of each verb on this connection is logged at once; later ones are counted and logged at
    /// close.
    private func noteGuestRefusal(verb: String, reason: String) {
        var key = verb
        if guestRefusalCounts[key] == nil, guestRefusalCounts.count >= Self.guestRefusalVerbLimit {
            key = "other"
        }
        let count = (guestRefusalCounts[key] ?? 0) + 1
        guestRefusalCounts[key] = count
        if count == 1 {
            GuestServingPolicy.logRefused(deviceID: deviceID, verb: verb, reason: reason)
        }
    }

    /// A message's case name, the verb in G2.
    /// The v2 wire tag is the Swift case name for every client verb (pinned against the reflected
    /// name by `ConnectionHandlerEncodeCountTests`).
    static func verbName(_ msg: ClientMsg) -> String {
        ProtocolJSON.tag(of: msg, wireDialect: .v2)
    }

    /// Re-reads this connection's pin once and closes the connection (G3) when the pin is gone or carries another key
    /// (`revoked`), is a guest with no grant naming it (`no verified grant`), or carries a grant revision other than the
    /// one the `Welcome` carried (`grant revised r<old> to r<new>`; a connection welcomed as a member whose pin is now
    /// a guest, T3-9, reads as r0). A connection welcomed as a member is closed when its pin carries another key or has
    /// become a guest, but not merely because its pin is gone: as before T3, a tombstoned member's connection stays
    /// open until the peer disconnects, so the roster carrying the tombstone can still be gossiped to it (the mesh
    /// leave depends on that), and the device cannot reconnect. Returns whether it closed.
    /// Called by `SyncHost.reauthorizeGuests()` and by `run` once registration returns.
    func reauthorize() async -> Bool {
        guard !closed, let remoteKey = session?.remoteStaticKey, !deviceID.isEmpty else {
            return false
        }
        let pin = await store.device(deviceID)
        guard !closed else { return false }
        // A member's pin that is gone (tombstoned) keeps its connection; see the doc comment.
        if pin == nil, !peerIsGuest { return false }
        let welcomed = welcomedGrantRevision ?? 0
        let reason: String?
        if let pin, pin.staticPublicKey == remoteKey {
            if pin.isGuest {
                if let grant = pin.grant, grant.deviceID == deviceID {
                    reason = peerIsGuest && grant.revision == welcomed
                        ? nil : "grant revised r\(welcomed) to r\(grant.revision)"
                } else {
                    reason = "no verified grant"
                }
            } else if peerIsGuest {
                // A guest's pin that is now a member (re-paired): its rights changed, so it learns
                // them from a fresh `Welcome`.
                reason = "grant revised r\(welcomed) to r0"
            } else {
                reason = nil
            }
        } else {
            reason = "revoked"
        }
        guard let reason else { return false }
        if peerIsGuest || pin?.isGuest == true {
            GuestServingPolicy.logClosed(deviceID: deviceID, reason: reason)  // G3
        } else {
            GuestServingPolicy.logMemberClosed(deviceID: deviceID)
        }
        await close()
        return true
    }
}

extension ConnectionHandler: Equatable, Hashable {
    nonisolated static func == (lhs: ConnectionHandler, rhs: ConnectionHandler) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// T3 (finding 5): settles a pairing answer once, from whichever of the bridge's answer and the cap comes first
/// (`ConnectionHandler.awaitPairingAnswer`). The loser's settle is ignored.
private final class PairingAnswerRace<Answer: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: (answer: Answer, capped: Bool)?
    private var waiter: CheckedContinuation<(Answer, Bool), Never>?

    func settle(_ answer: Answer, capped: Bool) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = (answer, capped)
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: (answer, capped))
    }

    func value() async -> (Answer, Bool) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Answer, Bool), Never>) in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(returning: (outcome.answer, outcome.capped))
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
}

/// One connection's outbound queue as the footprint line sees it: read-only, built from the
/// accounting the back-pressure guards already keep, never fed back into them.
public struct ConnectionBacklogSnapshot: Sendable, Equatable {
    /// The peer's short device fingerprint and the transport's description, as the back-pressure
    /// log lines name it.
    public var peer: String
    /// Bytes the transport reports unwritten (`outboundBacklogBytes`); nil when the channel
    /// cannot tell and so has no back-pressure.
    public var backlogBytes: Int?
    /// Bytes the channel reports for diagnostics only (`diagnosticBufferedBytes`), e.g. the relay
    /// socket's send buffer. For relay-room channels this is the shared room socket's figure.
    public var diagnosticBufferedBytes: Int?
    /// Bytes sent per message kind since the backlog last stood at the watch floor or below.
    public var bytesByKind: [String: Int]
    public var bulkPaused: Bool
    public var shed: Bool
    /// The channel's transport, when it names one.
    public var transport: SyncTransportHint?
    /// The authenticated device ID's first 16 characters (empty before the handshake): the key
    /// the footprint line groups a device's connections and lane outboxes by.
    public var device: String
    /// How long the oldest unwritten byte has waited, at least: since the backlog was last empty
    /// or last had anything written. Nil while nothing is queued or the channel cannot tell.
    public var oldestQueuedAgeMs: Int?

    public init(
        peer: String, backlogBytes: Int? = nil, diagnosticBufferedBytes: Int? = nil,
        bytesByKind: [String: Int] = [:], bulkPaused: Bool = false, shed: Bool = false,
        transport: SyncTransportHint? = nil, device: String = "", oldestQueuedAgeMs: Int? = nil
    ) {
        self.peer = peer
        self.backlogBytes = backlogBytes
        self.diagnosticBufferedBytes = diagnosticBufferedBytes
        self.bytesByKind = bytesByKind
        self.bulkPaused = bulkPaused
        self.shed = shed
        self.transport = transport
        self.device = device
        self.oldestQueuedAgeMs = oldestQueuedAgeMs
    }
}

extension SyncHost {
    /// How long a connection's bulk streams may stay paused on back-pressure with the transport
    /// writing none of its backlog before the connection is closed (`no progress`), at any
    /// backlog size. The 30 s stall rule applies only past the 128 MiB limit, so a stuck pause
    /// below it held its bytes forever (2026-10-28). Four times that window: a link that is
    /// merely slow writes something well inside it. The footprint line flags a peer whose oldest
    /// queued byte is older than this as stalled.
    public static let defaultBulkNoProgressDeadline: Duration = .seconds(120)
}

extension ConnectionHandler {
    /// This connection's outbound queue right now (diagnostics only).
    func backlogDiagnostics() -> ConnectionBacklogSnapshot {
        let backlog = connection.outboundBacklogBytes
        var oldestQueuedAgeMs: Int?
        if let backlog, backlog > 0 {
            // Read-only: a backlog below what the last sample left (plus what was sent since)
            // was written meanwhile, so its oldest byte is fresh.
            if backlog < lastBacklogSample + bytesSentSinceSample {
                oldestQueuedAgeMs = 0
            } else if let since = backlogProgressAt {
                let age = since.duration(to: backpressureNow())
                oldestQueuedAgeMs = Int(age.components.seconds * 1000)
                    + Int(age.components.attoseconds / 1_000_000_000_000_000)
            }
        }
        return ConnectionBacklogSnapshot(
            peer: logPeer, backlogBytes: backlog,
            diagnosticBufferedBytes: connection.diagnosticBufferedBytes,
            bytesByKind: queuedBytesByKind, bulkPaused: bulkPaused, shed: shedForBacklog,
            transport: connection.transport, device: String(deviceID.prefix(16)),
            oldestQueuedAgeMs: oldestQueuedAgeMs)
    }
}

// MARK: - Retention roots (org.hydrangea.retention.roots)

extension ConnectionHandler {
    /// `head` as this client may receive it: a retention longer than the head tail keeps only its
    /// newest roots, with the full count and digest stated when the client can complete them from
    /// the roots view (it advertised `canPageHydrangeaRetentionRoots`, live views are negotiated,
    /// and its scope clears the SDK view floor). Applied at the heads reply and at
    /// `pushHydrangeaHeadAdvanced`, after the per-client projection, so no head over the tail ever
    /// reaches a frame.
    func boundedRetention(_ head: HydrangeaHead) -> HydrangeaHead {
        HydrangeaRetentionRoots.bounded(
            head,
            stateSummary: clientPagesHydrangeaRetentionRoots && liveViews != nil
                && appMessagePeer.grantedScope >= .control,
            digest: { Self.retentionDigests.digest(of: $0, head: head) })
    }

    /// The digest every connection states for a head's full list, per (lane, manifest), so a
    /// 70k-root head is hashed once per head advance rather than once per reply and push per
    /// client. Process-wide: every connection serves the same store.
    static let retentionDigests = RetentionDigestCache()

    /// Lane-and-manifest keyed digests of full root lists. An entry is reused only while the list
    /// still has its count and its first and last roots: a head's list changes at one manifest
    /// only by a full-mode withdrawal, which removes roots and so changes the count. A stale entry
    /// could only make a capable client's page-in fail its digest check (the head stays partial and
    /// is retried), never vouch for roots nobody holds.
    final class RetentionDigestCache: @unchecked Sendable {
        private struct Entry {
            let count: Int
            let first: HydrangeaRetainedRestoreRoot?
            let last: HydrangeaRetainedRestoreRoot?
            let digest: String
        }

        static let capacity = 256
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private var order: [String] = []
        /// Full digests computed (cache misses). Read by tests.
        private(set) var misses = 0

        func digest(of roots: [HydrangeaRetainedRestoreRoot], head: HydrangeaHead) -> String {
            let key = [
                head.key.projectUUID.uuidString, head.key.stream.rawValue,
                head.key.sessionID ?? "", head.ownerDeviceID ?? "", head.manifestID,
            ].joined(separator: "|")
            let cached = lock.withLock { () -> String? in
                guard let entry = entries[key], entry.count == roots.count,
                    entry.first == roots.first, entry.last == roots.last
                else { return nil }
                order.removeAll { $0 == key }
                order.append(key)
                return entry.digest
            }
            if let cached { return cached }
            let digest = HydrangeaRetentionRoots.memoizedDigest(roots)
            lock.withLock {
                misses += 1
                if entries[key] == nil { order.append(key) }
                entries[key] = Entry(
                    count: roots.count, first: roots.first, last: roots.last, digest: digest)
                while order.count > Self.capacity {
                    entries.removeValue(forKey: order.removeFirst())
                }
            }
            return digest
        }
    }

    /// The large- and refused-frame lines' detail for a heads frame: the largest head's encoded
    /// size and root count, and for a reply the head count and total roots, because one oversized
    /// head (build 1026: 15.4 MB of retained roots) reads very differently from many small ones.
    static func headsFrameDetail(_ msg: HostMsg) -> String {
        let heads: [HydrangeaHead]
        switch msg {
        case .hydrangeaHeads(let reply): heads = reply.heads
        case .hydrangeaHeadAdvanced(let head): heads = [head]
        default: return ""
        }
        func roots(_ head: HydrangeaHead) -> Int {
            head.retention?.retainedRestoreRootCount ?? head.retention?.retainedRestoreRoots.count
                ?? 0
        }
        var largest = (bytes: 0, roots: 0)
        for head in heads {
            let bytes = (try? ProtocolJSON.encode(head).count) ?? 0
            if bytes > largest.bytes { largest = (bytes, roots(head)) }
        }
        var detail = " head=\(largest.bytes)B roots=\(largest.roots)"
        if heads.count > 1 {
            detail += " heads=\(heads.count) totalRoots=\(heads.reduce(0) { $0 + roots($1) })"
        }
        return detail
    }
}

/// The producer behind `org.hydrangea.retention.roots`: one view pages one head's full retained-root
/// list (`HydrangeaRetentionRootsChannel`). The node routes the namespace here
/// (`HydrangeaSDKLiveViewRouting`) with its durability heads, the same source the heads reply is
/// bounded from, so the digest a client validates against is the one this host stated.
///
/// Live views are lossy (an `append` run past the mux's cap is discarded for a resync), so each
/// page waits for credit and is sized to a tenth of the path's append cap; a resync starts the list
/// over behind a fresh `replace`, which the client resets on.
public final class HydrangeaRetentionRootsProducer: SyncLiveViewProducer, @unchecked Sendable {
    public typealias HeadsSource = @Sendable (_ projectUUID: UUID) async -> [HydrangeaHead]

    private let sink: SyncLiveViewSink
    private let header: HydrangeaRetentionRootsHeader
    private let roots: [HydrangeaRetainedRestoreRoot]
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var round = 0

    private init(
        sink: SyncLiveViewSink, header: HydrangeaRetentionRootsHeader,
        roots: [HydrangeaRetainedRestoreRoot]
    ) {
        self.sink = sink
        self.header = header
        self.roots = roots
    }

    /// `notFound` when this host's current head for the lane is not the requested one (it moved
    /// on, or never held it) or carries no complete recognised retention; `error` for params that
    /// do not decode; `unsupported` for another channel version.
    public static func open(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink, heads: HeadsSource
    ) async throws -> HydrangeaRetentionRootsProducer {
        let params: HydrangeaRetentionRootsParams
        do {
            params = try request.params.decoded(as: HydrangeaRetentionRootsParams.self)
        } catch {
            throw LiveViewTerminated(reason: .error)
        }
        guard params.channelVersion == HydrangeaRetentionRootsChannel.currentVersion else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        guard let head = await heads(params.key.projectUUID).first(where: {
            $0.key == params.key && $0.manifestID == params.manifestID
                && (params.writerDeviceID == nil || $0.ownerDeviceID == params.writerDeviceID)
        }),
            let retention = head.retention, retention.v == HydrangeaHeadRetention.version,
            !HydrangeaRetentionRoots.isPartial(retention)
        else { throw LiveViewTerminated(reason: .notFound) }
        let roots = retention.retainedRestoreRoots
        let producer = HydrangeaRetentionRootsProducer(
            sink: sink,
            header: HydrangeaRetentionRoots.header(
                for: roots, haveCount: params.haveCount, haveDigest: params.haveDigest),
            roots: roots)
        producer.restart()
        return producer
    }

    public func resync() async { restart() }

    public func cancel() async {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    /// The bytes one page's blob may take on `path`: a tenth of the mux's append cap (256 KiB
    /// local, 64 KiB relayed), so the most a full credit window can queue stays under it.
    static func pageBytes(for path: LiveViewPath) -> Int {
        path.pathClass == .relayed ? 64 * 1024 / 10 : 256 * 1024 / 10
    }

    private func restart() {
        lock.withLock {
            task?.cancel()
            round += 1
            let epoch = "r\(round)"
            task = Task { [weak self] in await self?.pump(epoch: epoch) }
        }
    }

    private func pump(epoch: String) async {
        guard let body = try? JSONValue(parsing: ProtocolJSON.encode(header)),
            sink.emit(epoch: epoch, mode: .replace, body: body) != nil
        else { return }
        var offset = header.start
        while offset < header.end {
            await sink.waitForCredit()
            guard !Task.isCancelled, sink.isOpen else { return }
            let count = min(
                HydrangeaRetentionRoots.rootsPerPage(maxBytes: Self.pageBytes(for: sink.path)),
                header.end - offset)
            guard
                let blob = try? HydrangeaRetentionRoots.encodePage(
                    roots[offset..<(offset + count)]),
                let page = try? JSONValue(
                    parsing: ProtocolJSON.encode(HydrangeaRetentionRootsPage(offset: offset))),
                // Nil: the view is gone, or the mux is discarding appends until a resync's
                // `replace`; either way this round is over.
                sink.emit(epoch: epoch, mode: .append, body: page, blob: blob) != nil
            else { return }
            offset += count
        }
        guard !Task.isCancelled else { return }
        sink.finish(.complete)
    }
}
