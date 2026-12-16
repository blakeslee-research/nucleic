import Foundation

/// The initiator-side sync engine (the phone). Mirrors the host's `ConnectionHandler`: sends
/// the plaintext preamble, runs the Noise handshake (XXpsk0 to pair, IK to reconnect),
/// exchanges hello/welcome, then surfaces every `HostMsg` as an `Event` and accepts
/// `ClientMsg`s via `send`. Transport-agnostic over `FrameChannel`, so the iOS app wires it
/// to NWConnection and tests wire it to an in-memory pipe.
public actor SyncClient {
    public enum Mode: Sendable {
        case pair(secret: Data)   // XXpsk0, first-time pairing
        case reconnect            // IK against the pinned host static
    }

    public enum Event: Sendable {
        case connecting
        case ready(Welcome)
        case sessionList([SessionSummary])
        case snapshot(SessionSnapshot)
        case events(EventBatch)
        case approvalRequested(ApprovalRequest)
        case approvalResolved(ApprovalResolved)
        case sessionUpdated(SessionSummary)
        case dashboard(DashboardSnapshot)
        case sessionDiff(WireSessionDiff)
        /// The host's mesh peer list, answering `ClientMsg.listPeers` (mesh P4).
        case peerList([PeerSummary])
        /// The host's mesh roster (mesh "join") — live members + revocation tombstones. The
        /// initiator merges it: a Mac auto-pins unknown mac members, a phone adds them to its
        /// paired-hosts registry, and both drop tombstoned devices.
        case meshRoster(MeshRosterPush)
        // Session transfer replies (mesh P5) — the source drives a transfer as a client of the
        // destination and observes the destination's answers through these events.
        case transferAccept(TransferAccept)
        case transferReject(TransferReject)
        case transferReady(String)
        case transferCommitted(String)
        case transferChunkAck(TransferChunkAck)
        // Full-transcript mesh sync replies — the requester drives a fetch as a client of the
        // holder and observes the holder's answers through these events (keyed by requestID).
        case transcriptChunk(TranscriptChunk)
        case transcriptFetchComplete(TranscriptFetchComplete)
        case transcriptUnavailable(TranscriptUnavailable)
        // Hydrangea shard replication replies + push (docs/HYDRANGEA_SHARDING.md §8.1) — a mirror
        // drives its fetches as a client of the holder and observes the answers here (keyed by
        // requestID); `hydrangeaHeadAdvanced` is the owner's unsolicited push.
        case hydrangeaHeads(HydrangeaHeadsReply)
        case hydrangeaHeadAdvanced(HydrangeaHead)
        case hydrangeaStorageChanged(WireHydrangeaStoragePresence)
        case hydrangeaManifestData(HydrangeaBlobData)
        case hydrangeaManifestUnavailable(HydrangeaBlobUnavailable)
        case hydrangeaShardData(HydrangeaBlobData)
        case hydrangeaShardUnavailable(HydrangeaBlobUnavailable)
        // Hydrangea lock verbs (HYDRANGEA_SHARDING §17.5): the authority's arbitration answer for a
        // remote acquire, and its unsolicited push on every lock-ledger append.
        case hydrangeaLockDecision(HydrangeaLockDecisionMsg)
        /// The batched, non-waiting answer to `hydrangeaLockTryAcquire` (exactly one per request).
        case hydrangeaLockTryDecision(HydrangeaLockTryDecision)
        case hydrangeaLockLedgerAdvanced(HydrangeaHead)
        /// The owner pushed the current collapsed Bash summaries for a subscribed session (mesh
        /// session sync) — a viewer drops each line onto its matching card.
        case toolSummaries(ToolSummaryBatch)
        /// A subscribed session's transcript was truncated in place (undo/revert) — the viewer
        /// drops every event past `throughSeq` so its transcript shrinks to match the owner's.
        case transcriptReverted(TranscriptReverted)
        /// The host issued (or refreshed) this device's relay credential (mesh P2) — persist
        /// it so the relay is dialable as a fallback on the next reconnect.
        case relayMembership(WireRelayMembership)
        /// A pairing/join code a connected Mac minted at this client's request
        /// (`ClientMsg.requestPairingCode`) — the `nucleic://pair?d=…` string to show as a QR /
        /// copyable code. `nil` when the host couldn't mint one right now.
        case pairingCode(String?)
        /// A Mac is trying to join and needs allow/deny, forwarded here so this client can approve
        /// the join (`ClientMsg.respondMacPair`) instead of walking to the accepting Mac.
        case macPairRequested(WireMacPairRequest)
        /// The pending Mac-pair (by `deviceID`) was answered/withdrawn — dismiss the prompt.
        case macPairResolved(String, Bool)
        /// The host delegated one intelligence call here (runner §5) — run it on the local AFM
        /// queue and answer `ClientMsg.intelligenceResult` with the same id. Pushed only when
        /// this client advertised `WireClientCapabilities.canProvideIntelligence`.
        case intelligenceRequest(WireIntelligenceRequest)
        /// The host lacks credentials it needs to run agents (runner §6) — a holding device
        /// seals them to the carried key and answers `ClientMsg.credentialProvision`.
        case credentialNeeded(WireCredentialNeed)
        /// The host rotated a credential (it holds the refresh lease) and mirrors the new
        /// revision, sealed to this device's sealing key — merge into the local vault.
        case credentialUpdate(SealedCredentialEnvelope)
        /// Credential kinds were deleted mesh-wide (key deletion from any device) — clear the
        /// matching local copies and record the tombstones (`deletedAt`-monotonic) so this
        /// device's own manifest stops offering them.
        case credentialRevoked([CredentialTombstone])
        /// The outcome of this client's `createProject` (CLOUD_RUNTIME §4.3), keyed by its
        /// requestID — success (project id + name) or a human-readable failure.
        case projectCreated(WireProjectCreated)
        /// The peer shared its runner-pool credential (HYDRANGEA_RUNNER item 4) — persist the
        /// newest revision so this device manages the same pool.
        case runnerPoolCredential(WireRunnerPoolCredential)
        /// The definitive outcome of a mesh-dispatched `startChat` this client sent (mesh
        /// dispatch), correlated by its `requestID`.
        case chatStarted(WireChatStarted)
        /// A live batch of mesh casts (this client sent `castSubscribe`) — dedup on
        /// `(originHostID, channel, castSeq)` and apply.
        case casts(CastBatch)
        /// Catch-up for one (origin, channel) of the cast feed — apply batches in order,
        /// honoring `reset`, and advance the cursor to `tipSeq` on `complete`.
        case castCatchUp(CastCatchUp)
        /// The account-level synced settings changed (`HostMsg.settings`) — replace the local
        /// mirror. The connect-time value arrives inside `ready(Welcome)`'s `Welcome.settings`.
        case settings(SyncedSettings)
        /// The host re-resolved the Intelligence rail's routes (`HostMsg.intelligenceCatalog`) —
        /// replace the local mirror so the rail's preview follows the host's live provider/quota
        /// posture. The connect-time value arrives inside `ready(Welcome)`'s `Welcome.intelligence`.
        case intelligenceCatalog(WireIntelligenceCatalog)
        /// The host's resolved rail ladder for one draft or chat (`HostMsg.intelligencePreview`),
        /// answering this client's `ClientMsg.previewIntelligence` by `requestID`.
        case intelligencePreview(WireIntelligencePreview)
        /// The consent challenge for a remote agent sign-in this client began
        /// (`ClientMsg.agentLoginBegin`, docs/REMOTE_AGENT_LOGIN.md): open the authorize URL in
        /// a browser and capture the redirect as described.
        case agentLoginChallenge(WireAgentLoginChallenge)
        /// The definitive outcome of this client's sign-in attempt, keyed by requestID.
        case agentLoginResult(WireAgentLoginResult)
        /// The host's per-provider install/auth state (and which providers it can broker a
        /// sign-in for) — pushed post-hello and on every change.
        case agentAuthStatus([WireProviderAuthStatus])
        /// A schema-blind application event. The namespace owner interprets the body.
        case appEvent(namespace: String, body: JSONValue)
        /// The host answered this client's `directOffer` (Hydrangea direct, SYNC §3.3) with its
        /// own candidates/NAT/token — start punching.
        case directAnswer(DirectPunchOffer)
        /// The host's QUIC listener is up on the selected candidate — dial the direct leg now.
        case directGo
        /// The host declined the direct upgrade — stay on relay, back off.
        case directDecline(String)
        case wireError(WireError)
        case failed(String)
        case closed
    }

    private let channel: any FrameChannel
    private let identity: DeviceIdentity
    private let hostStaticKey: Data
    private let mode: Mode
    private let deviceID: String
    private let deviceLabel: String
    private let scopeClaim: DeviceScope
    private let pushToken: String?
    private let pushTopic: String?
    private let releaseChannel: ReleaseChannel?
    private let deviceKind: String?
    private let clientCaps: WireClientCapabilities?
    private let addresses: PeerAddresses?
    private let protocolVersion: Int
    private let wireDialect: HydrangeaWireDialect
    /// The rights asked for in the pairing `Hello` (tenancy plan §4). Nil leaves the key absent.
    private let requestedGrants: [DeviceGrant]?
    /// Open live views on this connection (LiveViewClient.swift).
    let liveViews: LiveViewClientTable

    private var session: SecureSession?
    private var emit: AsyncStream<Event>.Continuation?

    /// Set when this connection died while offering a dialect newer than v1, in a way an
    /// older host would produce. See `shouldRetryAtLegacyVersion()`.
    private var retryAtLegacyVersion = false

    // Inbound FIFO (same pattern as the host handler).
    private var pending: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var inboundFinished = false

    // Application-level keepalive. The transport layers can't all detect a silently-dead link:
    // LAN has TCP keepalive and relay has a WebSocket ping, but the tailnet channel is a raw
    // socketpair fd pumped by the embedded node — a half-open WireGuard tunnel never delivers an
    // EOF, so the fd stays "open", `messageLoop` blocks forever, and the app is stranded in a
    // phantom `.connected` state that only a full re-pair clears. Driving the wire's existing
    // ping/pong (the host answers a `.ping` with a `.pong`) and enforcing a deadline on *any*
    // inbound frame gives every transport a liveness probe: a missed deadline closes the channel,
    // which surfaces as `.closed` and lets the host connection reconnect.
    private static let pingInterval: Duration = .seconds(20)
    private static let livenessDeadline: Duration = .seconds(55)
    private var lastInboundAt: ContinuousClock.Instant?
    private var keepaliveTask: Task<Void, Never>?

    public init(
        channel: any FrameChannel, identity: DeviceIdentity, hostStaticKey: Data,
        mode: Mode, deviceID: String, deviceLabel: String,
        scopeClaim: DeviceScope = .control, pushToken: String? = nil,
        pushTopic: String? = nil,
        releaseChannel: ReleaseChannel? = nil,
        deviceKind: String? = nil, clientCaps: WireClientCapabilities? = nil,
        addresses: PeerAddresses? = nil,
        protocolVersion: Int = SyncProtocol.defaultOutboundVersion,
        requestedGrants: [DeviceGrant]? = nil
    ) {
        precondition(SyncProtocol.supports(protocolVersion), "unsupported sync protocol version")
        self.channel = channel
        self.identity = identity
        self.hostStaticKey = hostStaticKey
        self.mode = mode
        self.deviceID = deviceID
        self.deviceLabel = deviceLabel
        self.scopeClaim = scopeClaim
        self.pushToken = pushToken
        self.pushTopic = pushTopic
        self.releaseChannel = releaseChannel
        self.deviceKind = deviceKind
        self.clientCaps = clientCaps
        self.liveViews = LiveViewClientTable(
            clientReceives: clientCaps?.canReceiveLiveViews == true)
        self.addresses = addresses
        self.protocolVersion = protocolVersion
        self.wireDialect = HydrangeaWireDialect(protocolVersion: protocolVersion)!
        self.requestedGrants = requestedGrants
    }

    /// The session's static public key once established — pin this at pairing.
    public func hostKey() -> Data? { session?.remoteStaticKey }

    /// The established session's channel-binding hash (nil before the handshake completes) —
    /// what the direct-path upgrade derives the multipath mux's control key from
    /// (`MultipathFrameChannel.bindingKey(handshakeHash:)`, SYNC §3.3).
    public func handshakeHash() -> Data? { session?.handshakeHash }

    /// Whether the dialer should redial this same endpoint once at `SyncProtocol.legacyVersion`
    /// (§7.2). Only meaningful once the event stream has finished; a client that reached
    /// `.ready` never sets it.
    ///
    /// The trigger is *not* a decoded `.protocolVersion` rejection. A host that predates dialect
    /// negotiation rejects the plaintext preamble inside its own handshake stage, before a
    /// secure session exists — so its `sendIfPossible(.error(…))` has nothing to seal the
    /// rejection with and sends nothing, and this client only ever observes the channel closing.
    /// "Died in the handshake stage while offering better than v1" is therefore the only signal
    /// the deployed fleet actually emits. An explicit `.protocolVersion` error also counts, for a
    /// host new enough to send one.
    ///
    /// It is deliberately broad: an unknown-device or revoked-pin rejection dies in the same
    /// stage and is indistinguishable from a version rejection, so those endpoints pay one extra
    /// dial. They were already failing, and the existing reconnect backoff bounds the cost.
    public func shouldRetryAtLegacyVersion() -> Bool { retryAtLegacyVersion }

    public func start() -> AsyncStream<Event> {
        AsyncStream { continuation in
            self.emit = continuation
            Task { await self.run() }
        }
    }

    /// What `send` did with a message. Callers that nobody waits on may ignore it; a caller whose
    /// user is waiting for the outcome (a command, an approval answer) must not report success
    /// for anything but `.sent`.
    public enum SendResult: Sendable, Equatable {
        /// The message was sealed and handed to a live channel. It is not acknowledged by the
        /// peer: a connection that dies afterwards still loses it, and the peer may refuse it.
        case sent
        /// There is no session: the handshake has not completed yet, or the connection has
        /// closed (the peer closed it, the keepalive found it dead, or `disconnect()` was
        /// called). The message was dropped, and the caller should tell its user the device is
        /// not connected to that host right now.
        case noSession
        /// The message could not be encoded or sealed (today, content nested deeper than the
        /// wire's 64 levels): it was not sent and the refusal is logged. A message a receiver
        /// acts on is never altered to make it fit, so retrying the same message cannot succeed
        /// and the caller must tell its user it was not delivered (an approval answer has to be
        /// given on the host itself).
        case refused
    }

    /// Seals `msg` and hands it to the channel, telling the caller whether it went out.
    @discardableResult
    public func send(_ msg: ClientMsg) -> SendResult {
        guard let session, !connectionEnded else { return .noSession }
        if case .ping = msg { notePingSent() }
        let frame: Data
        do {
            if hostReadsByteStrings {
                // The host's Welcome said its decoder takes a byte string wherever it expects
                // `Data`. The compact form is about half the size, so a frame the integer array
                // would have pushed past the cap can now fit; the one size check is the cap
                // itself (the host closes the connection on a longer frame), made before sealing
                // so a refused frame does not advance the send nonce.
                frame = try session.seal(
                    msg, wireDialect: wireDialect, encoderOptions: .dataAsByteString,
                    maxFrameSize: WireFraming.maxFrameSize)
            } else {
                // The same cap as above: a message whose integer-array encoding is over it is
                // refused before sealing (the nonce does not advance and the connection stays up)
                // instead of being sealed, reported `.sent`, and closing the connection when the
                // host reads the oversize length prefix.
                frame = try session.seal(
                    msg, wireDialect: wireDialect, maxFrameSize: WireFraming.maxFrameSize)
            }
        } catch {
            let kind = WireRefusalLog.caseName(msg)
            let subject = msg.refusalSubject
            let reason = WireRefusalLog.encodeReason(error)
            noteRefusal(
                "sync client did not send \(kind)\(subject): \(reason); the message was dropped",
                key: "send \(kind)\(subject) \(reason)")
            return .refused
        }
        channel.send(frame)
        return .sent
    }

    /// Whether the host's Welcome on THIS connection announced `WireCapabilities.canReceiveByteStrings`.
    /// False until a Welcome says so, so the first message a client sends (`hello`, sealed before
    /// any Welcome exists) is always in the integer-array form every host decodes. A client is
    /// dialled once and never reused, so the flag cannot outlive the connection it was read on: a
    /// reconnect builds a new client, which starts false and learns the next host's answer. A Welcome
    /// that arrives again on the same session replaces it. It changes only how this client encodes.
    private var hostReadsByteStrings = false

    /// Set once the connection is over (`run()` ending, or `disconnect()`), after which `send`
    /// answers `.noSession` instead of handing a frame to a dead channel. A client is dialled
    /// once; it is never reused for a second `run()`.
    private var connectionEnded = false

    /// Refused sends and undecodable host frames on this connection, one line per distinct kind,
    /// subject and reason, capped (`WireRefusalLog`). Never content.
    private var refusalLog = WireRefusalLog()
    /// The last such line logged. Read by tests.
    package var lastRefusalLine: String? { refusalLog.lastLine }
    /// How many such lines were logged. Read by tests.
    package var refusalLineCount: Int { refusalLog.admittedCount }

    private func noteRefusal(_ line: String, key: String) {
        guard let admitted = refusalLog.admit(line, key: key) else { return }
        WireRefusalLog.emitSyncClientLine(admitted)
    }

    public func disconnect() {
        connectionEnded = true
        keepaliveTask?.cancel(); keepaliveTask = nil; channel.close()
    }

    // MARK: - Heartbeat sampling (platform plan B4 low-latency tier)

    // The wire's existing payload-free `.ping`/`.pong` doubles as the sub-second heartbeat, so no
    // new message kind exists. A reliable ordered channel answers pings in order, so a FIFO of
    // send instants pairs each `.pong` with its ping; the keepalive's own pings take a slot too
    // (flagged), which keeps the pairing exact while both run. Only heartbeat pongs reach the
    // observer.
    private var pendingPings: [(sentAt: ContinuousClock.Instant, heartbeat: Bool)] = []
    private var sendingHeartbeat = false
    private var pongObserver: (@Sendable (Duration) -> Void)?

    /// Called with the round-trip time of each answered heartbeat ping. Pass nil to clear.
    public func setPongObserver(_ observer: (@Sendable (Duration) -> Void)?) {
        pongObserver = observer
    }

    // MARK: - Lane frames (HYDRANGEA_CONVERGENCE_B5_PLAN.md M1)

    // `laneFrame` is not an `Event`: every exhaustive `Event` switch (iOS, the C bridge, the smoke
    // client) would have to learn it, and only a lane follower reads one. Frames instead go, in
    // arrival order, through one bounded stream to the sink a follower installs. Without a sink a
    // frame is dropped; a follower notices the gap in `opSeq` and attaches again.
    private var laneFrameSink: AsyncStream<LaneFrame>.Continuation?

    /// Delivers every `laneFrame` on this connection to `sink`, in order, until the connection
    /// ends. Replaces any earlier sink; nil removes it.
    public func setLaneFrameSink(_ sink: (@Sendable (LaneFrame) async -> Void)?) {
        laneFrameSink?.finish()
        laneFrameSink = nil
        guard let sink else { return }
        let (stream, continuation) = AsyncStream<LaneFrame>.makeStream(
            bufferingPolicy: .bufferingOldest(1024))
        laneFrameSink = continuation
        Task { for await frame in stream { await sink(frame) } }
    }

    // MARK: - Bridge events (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3)

    // Like lane frames, bridge replies and bytes are not `Event`s: only the bridge machinery
    // reads them. Unlike lane frames they are never dropped while a sink is installed (the
    // stream is unbounded): a bridge stream must stay gap-free, and its producer is already
    // bounded by the far mux's retransmit cap and the bridge's per-stream buffer.
    private var bridgeSink: AsyncStream<BridgeClientEvent>.Continuation?

    /// Delivers every bridge message on this connection to `sink`, in order, until the
    /// connection ends. Replaces any earlier sink; nil removes it. Without a sink they are
    /// dropped, and a stream the client opened then times out.
    public func setBridgeSink(_ sink: (@Sendable (BridgeClientEvent) async -> Void)?) {
        bridgeSink?.finish()
        bridgeSink = nil
        guard let sink else { return }
        let (stream, continuation) = AsyncStream<BridgeClientEvent>.makeStream()
        bridgeSink = continuation
        Task { for await event in stream { await sink(event) } }
    }

    /// Sends one heartbeat ping and returns its send instant. Before the session is up nothing is
    /// sealed or queued, so no pong can ever pair with it.
    @discardableResult
    public func sendHeartbeatPing() -> ContinuousClock.Instant {
        let sentAt = ContinuousClock.now
        sendingHeartbeat = true
        send(.ping)
        sendingHeartbeat = false
        return sentAt
    }

    private func notePingSent() {
        pendingPings.append((ContinuousClock.now, sendingHeartbeat))
        if pendingPings.count > 64 { pendingPings.removeFirst(pendingPings.count - 64) }
    }

    private func notePong() {
        guard !pendingPings.isEmpty else { return }
        let ping = pendingPings.removeFirst()
        if ping.heartbeat { pongObserver?(ping.sentAt.duration(to: ContinuousClock.now)) }
    }

    // MARK: - Run

    private func run() async {
        startPump()
        emit?.yield(.connecting)
        do {
            let secure = try await handshake()
            session = secure
            try await helloWelcome()
            startKeepalive()
            try await messageLoop()
        } catch let wire as WireError {
            noteDialectFailure(code: wire.code)
            emit?.yield(.wireError(wire))
        } catch {
            noteDialectFailure(code: nil)
            emit?.yield(.failed("\(error)"))
        }
        keepaliveTask?.cancel(); keepaliveTask = nil
        finishLiveViews()
        // A sink outlives no connection: a later session installs its own.
        laneFrameSink?.finish()
        laneFrameSink = nil
        bridgeSink?.finish()
        bridgeSink = nil
        // Before `.closed` is yielded, so a caller that reacts to it by sending sees `.noSession`.
        connectionEnded = true
        emit?.yield(.closed)
        emit?.finish()
        channel.close()
    }

    /// Decide, from how `run()` ended, whether a v1 redial is worth one dial. `session` is
    /// assigned the instant `handshake()` returns, so `session == nil` here means the failure
    /// happened *in* the handshake stage — which is exactly where an older host rejects us, and
    /// it does so silently (see `shouldRetryAtLegacyVersion()`).
    private func noteDialectFailure(code: WireError.Code?) {
        guard protocolVersion > SyncProtocol.legacyVersion else { return }
        if session == nil || code == .protocolVersion { retryAtLegacyVersion = true }
    }

    // MARK: - Keepalive / liveness

    /// Start probing the link once the session is up: ping on an interval, and close the channel if
    /// nothing at all has arrived within the deadline (a half-open transport). Runs on the actor.
    private func startKeepalive() {
        lastInboundAt = ContinuousClock.now
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard !Task.isCancelled else { break }
                let dead = await self?.probeLiveness() ?? true
                if dead { break }
            }
        }
    }

    /// One keepalive tick: if the deadline lapsed with no inbound frame the transport is dead in all
    /// but name — close it (→ `.closed` → reconnect). Otherwise nudge the host; its `.pong` (or any
    /// frame) refreshes the deadline, and the ping doubles as a NAT-binding keepalive. Returns
    /// whether the link was torn down.
    private func probeLiveness() -> Bool {
        if let last = lastInboundAt, last.duration(to: ContinuousClock.now) > Self.livenessDeadline {
            // Before the close, so a send in the window until the read loop ends is `.noSession`
            // and not `.sent` on a channel that is already closed.
            connectionEnded = true
            channel.close()
            return true
        }
        send(.ping)
        return false
    }

    /// Foreground liveness probe (the fast-reconnect path). iOS suspends a backgrounded app, which
    /// silently kills the socket — but no `.closed`/`.failed` is delivered while the app is frozen,
    /// so the connection can wake still believing it's live. Rather than wait out the 55s keepalive
    /// deadline, the client can ask this: ping now, then report whether the host answers (any inbound
    /// frame — the host replies to `.ping` with `.pong`) before `deadline`. Returns as soon as a
    /// frame arrives (≈1 RTT on a live LAN link), or `false` once the deadline lapses on a dead one.
    public func probeAlive(within deadline: Duration) async -> Bool {
        guard session != nil else { return false }
        let mark = ContinuousClock.now
        send(.ping)
        let step = Duration.milliseconds(50)
        var waited = Duration.zero
        while waited < deadline {
            try? await Task.sleep(for: step)
            if let last = lastInboundAt, last > mark { return true }
            waited += step
        }
        return false
    }

    private func handshake() async throws -> SecureSession {
        let psk: Data?
        let handshakeMode: HandshakeMode
        switch mode {
        case .pair(let secret): psk = secret; handshakeMode = .pair
        case .reconnect: psk = nil; handshakeMode = .reconnect
        }

        // Plaintext preamble so the host routes to the right pattern.
        let preamble = HandshakePreamble(
            protocolVersion: protocolVersion, mode: handshakeMode, deviceID: deviceID)
        channel.send(try CBOREncoder().encode(preamble))

        let driver = NoiseSession.makeInitiator(
            identity: identity, hostStaticKey: hostStaticKey, psk: psk)
        while !driver.isComplete {
            if driver.isMyTurnToWrite {
                channel.send(try driver.write())
            } else {
                guard let frame = await nextFrame() else { throw WireError(code: .unauthorized, message: "handshake closed") }
                _ = try driver.read(frame)
            }
        }
        return try driver.session()
    }

    private func helloWelcome() async throws {
        let hello = Hello(
            protocolVersion: protocolVersion,
            deviceID: deviceID, deviceLabel: deviceLabel,
            signingPublicKey: identity.signingPublicKey,
            scopeClaim: scopeClaim, pushToken: pushToken, pushTopic: pushTopic,
            channel: releaseChannel,
            deviceKind: deviceKind, clientCaps: clientCaps, addresses: addresses,
            requestedGrants: requestedGrants)
        send(.hello(hello))
        guard let frame = await nextFrame() else { throw WireError(code: .unauthorized, message: "closed before welcome") }
        guard let session else { throw WireError(code: .malformed, message: "no session") }
        let msg = try session.open(HostMsg.self, from: frame)
        switch msg {
        case .welcome(let welcome):
            guard welcome.protocolVersion == protocolVersion else {
                throw WireError(code: .protocolVersion, message: "negotiated protocol mismatch")
            }
            // Confirm the host's channel from this side too. The host has already gated the
            // hello, so an incompatible host normally replies with `.error` below; this also
            // covers a host that predates the host-side gate.
            if let mine = releaseChannel, let theirs = welcome.channel, !mine.isCompatible(with: theirs) {
                throw WireError(
                    code: .channelMismatch,
                    message: "host is a \(theirs.rawValue) build; this remote is \(mine.rawValue)")
            }
            liveViews.hostServes = welcome.capabilities.canServeLiveViews
            hostReadsByteStrings = welcome.capabilities.canReceiveByteStrings
            emit?.yield(.ready(welcome))
        case .error(let wire):
            // Surface the host's rejection (e.g. a channel mismatch) instead of masking it.
            throw wire
        default:
            throw WireError(code: .malformed, message: "expected welcome")
        }
    }

    private func messageLoop() async throws {
        while let frame = await nextFrame() {
            guard let session else { break }
            let msg: HostMsg
            do {
                msg = try session.open(HostMsg.self, from: frame)
            } catch where SecureSession.isAuthenticationFailure(error) {
                // A frame that fails authentication means this channel is under attack or out of step
                // (a frame from another connection generation, a corrupt stream, or tampering), so
                // the client ends the session, as the host does for the same failure, rather than
                // keep reading on a channel it can no longer vouch for. `run()` then ends and the
                // caller redials. It is not that no later frame could open: the decryptor's nonce
                // only advances on success, so a genuine frame after an injected one still would.
                // One forged frame can therefore end a connection, which a party able to inject
                // frames into the stream could do anyway by dropping one.
                noteRefusal(
                    "sync client ended: a host frame failed authentication", key: "authentication")
                break
            } catch {
                // Skipped as before (an older client meets newer tags this way), but said once.
                let reason = WireRefusalLog.decodeReason(error)
                noteRefusal(
                    "sync client skipped a host frame it could not decode: \(reason)",
                    key: "decode \(reason)")
                continue
            }
            switch msg {
            case .welcome(let w):
                liveViews.hostServes = w.capabilities.canServeLiveViews
                hostReadsByteStrings = w.capabilities.canReceiveByteStrings
                emit?.yield(.ready(w))
            case .sessionList(let l): emit?.yield(.sessionList(l))
            case .snapshot(let s): emit?.yield(.snapshot(s))
            case .events(let b): emit?.yield(.events(b))
            case .approvalRequested(let r): emit?.yield(.approvalRequested(r))
            case .approvalResolved(let r): emit?.yield(.approvalResolved(r))
            case .sessionUpdated(let s): emit?.yield(.sessionUpdated(s))
            case .dashboard(let d): emit?.yield(.dashboard(d))
            case .sessionDiff(let d): emit?.yield(.sessionDiff(d))
            case .peerList(let peers): emit?.yield(.peerList(peers))
            case .meshRoster(let roster): emit?.yield(.meshRoster(roster))
            case .transferAccept(let a): emit?.yield(.transferAccept(a))
            case .transferReject(let r): emit?.yield(.transferReject(r))
            case .transferReady(let id): emit?.yield(.transferReady(id))
            case .transferCommitted(let id): emit?.yield(.transferCommitted(id))
            case .transferChunkAck(let ack): emit?.yield(.transferChunkAck(ack))
            case .transcriptChunk(let chunk): emit?.yield(.transcriptChunk(chunk))
            case .transcriptFetchComplete(let done): emit?.yield(.transcriptFetchComplete(done))
            case .transcriptUnavailable(let un): emit?.yield(.transcriptUnavailable(un))
            case .hydrangeaHeads(let reply): emit?.yield(.hydrangeaHeads(reply))
            case .hydrangeaHeadAdvanced(let head): emit?.yield(.hydrangeaHeadAdvanced(head))
            case .hydrangeaStorageChanged(let presence):
                emit?.yield(.hydrangeaStorageChanged(presence))
            case .hydrangeaManifestData(let data): emit?.yield(.hydrangeaManifestData(data))
            case .hydrangeaManifestUnavailable(let un): emit?.yield(.hydrangeaManifestUnavailable(un))
            case .hydrangeaShardData(let data): emit?.yield(.hydrangeaShardData(data))
            case .hydrangeaShardUnavailable(let un): emit?.yield(.hydrangeaShardUnavailable(un))
            case .hydrangeaLockDecision(let d): emit?.yield(.hydrangeaLockDecision(d))
            case .hydrangeaLockTryDecision(let d): emit?.yield(.hydrangeaLockTryDecision(d))
            case .hydrangeaLockLedgerAdvanced(let head): emit?.yield(.hydrangeaLockLedgerAdvanced(head))
            case .toolSummaries(let b): emit?.yield(.toolSummaries(b))
            case .transcriptReverted(let r): emit?.yield(.transcriptReverted(r))
            case .relayMembership(let m): emit?.yield(.relayMembership(m))
            case .pairingCode(let qr): emit?.yield(.pairingCode(qr))
            case .macPairRequested(let req): emit?.yield(.macPairRequested(req))
            case .macPairResolved(let id, let ok): emit?.yield(.macPairResolved(id, ok))
            case .intelligenceRequest(let req): emit?.yield(.intelligenceRequest(req))
            case .credentialNeeded(let need): emit?.yield(.credentialNeeded(need))
            case .credentialUpdate(let envelope): emit?.yield(.credentialUpdate(envelope))
            case .credentialRevoked(let tombstones): emit?.yield(.credentialRevoked(tombstones))
            case .projectCreated(let outcome): emit?.yield(.projectCreated(outcome))
            case .runnerPoolCredential(let credential): emit?.yield(.runnerPoolCredential(credential))
            case .chatStarted(let outcome): emit?.yield(.chatStarted(outcome))
            case .casts(let batch): emit?.yield(.casts(batch))
            case .castCatchUp(let catchUp): emit?.yield(.castCatchUp(catchUp))
            case .settings(let s): emit?.yield(.settings(s))
            case .intelligenceCatalog(let catalog): emit?.yield(.intelligenceCatalog(catalog))
            case .intelligencePreview(let preview): emit?.yield(.intelligencePreview(preview))
            case .agentLoginChallenge(let challenge): emit?.yield(.agentLoginChallenge(challenge))
            case .agentLoginResult(let result): emit?.yield(.agentLoginResult(result))
            case .agentAuthStatus(let statuses): emit?.yield(.agentAuthStatus(statuses))
            case .appEvent(let namespace, let body):
                emit?.yield(.appEvent(namespace: namespace, body: body))
            case .directAnswer(let offer): emit?.yield(.directAnswer(offer))
            case .directGo: emit?.yield(.directGo)
            case .directDecline(let reason): emit?.yield(.directDecline(reason))
            case .viewFrames(let batch): deliverLiveViewFrames(batch)
            case .viewClosed(let closed): liveViewClosed(closed)
            case .laneFrame(let frame): laneFrameSink?.yield(frame)
            case .bridgeOfferReply(let reply): bridgeSink?.yield(.offerReply(reply))
            case .bridgeOpened(let opened): bridgeSink?.yield(.opened(opened))
            case .bridgeData(let data): bridgeSink?.yield(.data(data))
            case .bridgeClosed(let close): bridgeSink?.yield(.closed(close))
            case .error(let e): emit?.yield(.wireError(e))
            case .pong: notePong()
            case .unknown: break
            }
        }
    }

    // MARK: - Inbound FIFO

    private func feed(_ frame: Data) {
        lastInboundAt = ContinuousClock.now   // any inbound frame is proof of life — refresh the keepalive deadline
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
        return await withCheckedContinuation { waiter = $0 }
    }
    private func startPump() {
        let frames = channel.frames()
        Task { [weak self] in
            for await frame in frames { await self?.feed(frame) }
            await self?.finishInbound()
        }
    }
}
