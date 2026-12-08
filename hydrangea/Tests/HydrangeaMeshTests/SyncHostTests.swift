import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
#if canImport(NIOCore)
import NIOCore
#endif

@Suite struct SyncHostTests {
    private func summary(
        _ id: String, status: SessionStatus = .running,
        workerParentSessionID: SessionID? = nil,
        workerRootSessionID: SessionID? = nil,
        appFacets: [String: JSONValue]? = nil
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: status, title: "auth-refactor", branch: "nucleic/auth",
            lastSeq: 10, diffStat: DiffStat(filesChanged: 2, added: 30, removed: 4),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            workerParentSessionID: workerParentSessionID,
            workerRootSessionID: workerRootSessionID,
            appFacets: appFacets)
    }

    private func snapshot(for id: String) -> SessionSnapshot {
        SessionSnapshot(
            summary: summary(id, status: .awaitingApproval),
            recentEvents: [AgentEvent(
                sessionID: SessionID(rawValue: id), seq: 9, at: Date(timeIntervalSince1970: 1),
                backend: .claudeCode, nativeType: nil,
                kind: .assistantText(TextChunk(messageID: "m", text: "working", isPartial: false)))],
            pendingApprovals: [], cursor: 10)
    }

    /// Spin up host + client over an in-memory pipe and pair them, returning everything the
    /// test needs to drive the conversation.
    private func makePaired(
        bridge: FakeSyncBridge, deviceID: String = "iphone-1", clientChannel: ReleaseChannel? = nil,
        protocolVersion: Int = SyncProtocol.defaultOutboundVersion,
        scopeClaim: DeviceScope = .control,
        clientCaps: WireClientCapabilities? = nil
    ) async throws -> (host: SyncHost, hostIdentity: DeviceIdentity, client: SyncClient, recorder: EventRecorder, phone: DeviceIdentity) {
        let hostIdentity = DeviceIdentity()
        let phoneIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)

        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()

        let client = SyncClient(
            channel: clientCh, identity: phoneIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID,
            deviceLabel: "Andrew's iPhone", scopeClaim: scopeClaim,
            releaseChannel: clientChannel, clientCaps: clientCaps,
            protocolVersion: protocolVersion)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return (host, hostIdentity, client, recorder, phoneIdentity)
    }

    @Test func versionTwoNegotiatesHydrangeaDialectEndToEnd() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s-v2")])
        let paired = try await makePaired(
            bridge: bridge, protocolVersion: HydrangeaWireDialect.v2.rawValue)

        let ready = await paired.recorder.waitFor {
            if case .ready = $0 { return true }
            return false
        }
        guard case .ready(let welcome) = ready else { return }
        #expect(welcome.protocolVersion == HydrangeaWireDialect.v2.rawValue)

        await paired.client.send(.listSessions)
        let sessions = await paired.recorder.waitFor {
            if case .sessionList = $0 { return true }
            return false
        }
        guard case .sessionList(let values) = sessions else { return }
        #expect(values.map(\.sessionID.rawValue) == ["s-v2"])
        await paired.host.stop()
    }

    @Test func pairsAndWelcomesWithControlScope() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let (host, _, _, recorder, phone) = try await makePaired(bridge: bridge)

        let ready = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("no welcome"); return }
        #expect(welcome.grantedScope == .control)
        #expect(welcome.host.hostName == "Andrew's Mac")
        #expect(welcome.capabilities.canModifyToolInput)

        // The host pinned this device with the phone's real static key.
        let devices = await host.pairedDevices()
        #expect(devices.count == 1)
        #expect(devices.first?.staticPublicKey == phone.staticPublicKey)
        #expect(devices.first?.deviceID == "iphone-1")
        await host.stop()
    }

    @Test func rejectsMismatchedReleaseChannel() async throws {
        // A beta host must refuse a canary remote (channels differ and neither pairing exception
        // applies). The remote surfaces the host's `.channelMismatch` and never pairs.
        let bridge = FakeSyncBridge(releaseChannel: .beta)
        let (host, _, _, recorder, _) = try await makePaired(bridge: bridge, clientChannel: .canary)

        let event = await recorder.waitFor {
            if case .wireError = $0 { return true } else if case .ready = $0 { return true } else { return false }
        }
        guard case .wireError(let error) = event else { Issue.record("expected channel rejection, got welcome"); return }
        #expect(error.code == .channelMismatch)
        #expect(await host.pairedDevices().isEmpty)
        await host.stop()
    }

    // MARK: Mesh P4 remainder — dedup, addresses, addressUpdate, mac-pairing confirm

    /// A pairing party may put any deviceID in the plaintext preamble. Claiming an *existing*
    /// device's id with a different key must be rejected, not silently rewrite that record.
    @Test func pairingWithAnExistingDeviceIDButDifferentKeyIsRejected() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let victim = DeviceIdentity()
        let attacker = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        // Victim pairs normally as "iphone-1".
        let (c1, s1) = MemoryChannel.pair()
        listener.push(s1)
        let p1 = await host.beginPairing()
        let victimClient = SyncClient(
            channel: c1, identity: victim, hostStaticKey: p1.hostStaticKey,
            mode: .pair(secret: p1.pairingSecret), deviceID: "iphone-1", deviceLabel: "iPhone")
        let rec1 = EventRecorder()
        await rec1.consume(victimClient.start())
        _ = await rec1.waitFor { if case .ready = $0 { return true } else { return false } }

        // Attacker with the (fresh) QR secret claims the same deviceID under a different key.
        let (c2, s2) = MemoryChannel.pair()
        listener.push(s2)
        let p2 = await host.beginPairing()
        let attackerClient = SyncClient(
            channel: c2, identity: attacker, hostStaticKey: p2.hostStaticKey,
            mode: .pair(secret: p2.pairingSecret), deviceID: "iphone-1", deviceLabel: "Evil")
        let rec2 = EventRecorder()
        await rec2.consume(attackerClient.start())
        let outcome = await rec2.waitFor {
            if case .wireError = $0 { return true }
            if case .ready = $0 { return true }
            return false
        }
        guard case .wireError(let wire) = outcome else { Issue.record("expected key-mismatch reject"); return }
        #expect(wire.code == .unauthorized)
        // The victim's pin is untouched — still the victim's key, still labelled "iPhone".
        let record = await store.device("iphone-1")
        #expect(record?.staticPublicKey == victim.staticPublicKey)
        #expect(record?.label == "iPhone")
        await host.stop()
    }

    /// A device that paired as a phone can't silently promote itself to a session-owning mac on
    /// a later hello — that grant needs the same accepting-side confirm as a fresh mac pairing.
    @Test func reconnectPromotingToMacRequiresConfirm() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let peer = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        // Pair as a plain phone: asked like every device (T3-7), approved as a member at control.
        let (c1, s1) = MemoryChannel.pair()
        listener.push(s1)
        let payload = await host.beginPairing()
        let phone = SyncClient(
            channel: c1, identity: peer, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "dev", deviceLabel: "iPhone")
        let rec1 = EventRecorder()
        await rec1.consume(phone.start())
        _ = await rec1.waitFor { if case .ready = $0 { return true } else { return false } }
        #expect(await bridge.inboundPairingAsks.count == 1)
        #expect(await bridge.inboundPairingAsks.first?.kind == .iphone)
        // The fake's default decision goes through `approveMacPairing`, once, for the pairing.
        let pairingAsks = await bridge.macPairingRequests.count
        #expect(pairingAsks == 1)

        // Reconnect over IK claiming to be a mac; the accepting side declines the promotion.
        await bridge.setApproveMacPairing(false)
        let (c2, s2) = MemoryChannel.pair()
        listener.push(s2)
        let asMac = SyncClient(
            channel: c2, identity: peer, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: "dev", deviceLabel: "Sneaky Mac",
            deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let rec2 = EventRecorder()
        await rec2.consume(asMac.start())
        let outcome = await rec2.waitFor {
            if case .wireError = $0 { return true }
            if case .ready = $0 { return true }
            return false
        }
        guard case .wireError = outcome else { Issue.record("expected promotion to be declined"); return }
        #expect(await bridge.macPairingRequests.count == pairingAsks + 1)
        #expect(await bridge.macPairingRequests.last?.deviceID == "dev")
        // The record stays a phone with no host capabilities.
        let record = await store.device("dev")
        #expect(record?.kind == .iphone)
        #expect(record?.capabilities == PeerCapabilities.none)
        await host.stop()
    }

    @Test func approvalBroadcastAndFirstResponderWins() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(sessions: [summary("s1")], snapshots: [sid: snapshot(for: "s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        // Must be subscribed to receive an approval push for that session.
        await client.send(.subscribe(Subscribe(sessionID: sid, sinceSeq: nil, verbosity: .full)))
        _ = await recorder.waitFor { if case .snapshot = $0 { return true } else { return false } }

        let approval = ApprovalRequest(
            id: ApprovalID(rawValue: "a1"), sessionID: sid, toolCallID: "t", toolName: "Bash",
            input: ["command": "rm -rf build/"], title: "Run command", risk: .destructive,
            createdAt: Date(timeIntervalSince1970: 2))
        await bridge.push(.approvalRequested(approval))

        let got = await recorder.waitFor { if case .approvalRequested = $0 { return true } else { return false } }
        guard case .approvalRequested(let req) = got else { Issue.record("no approval"); return }
        #expect(req.id == approval.id)

        await client.send(.approvalRespond(approval.id, .deny(reason: "nope")))
        // Wait (bounded) for the decision to traverse seal→decrypt→dispatch→bridge.
        let recorded = await poll { await bridge.respondedApprovals }
        #expect(recorded.count == 1)
        #expect(recorded.first?.0 == approval.id)
        // The remote answer is stamped with the authenticated peer's ResponderLabel — its
        // name paired with its identity fingerprint — not the local "mac-ui" placeholder.
        let responder = try #require(recorded.first?.2)
        let parts = ResponderLabel.split(responder)
        #expect(parts.fingerprint != nil)
        #expect(responder != "mac-ui")
        await host.stop()
    }

    @Test func appRequestRequiresControlAndForwardsOpaqueJSON() async throws {
        #expect(SyncAppMessage.isValidNamespace("com.example.fixture"))
        #expect(!SyncAppMessage.isValidNamespace("Com.example"))
        #expect(!SyncAppMessage.isValidNamespace("com.exámple"))
        let capabilities = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canRouteAppMessages: true)
        let clientCaps = WireClientCapabilities(canRouteAppMessages: true)
        let body = JSONValue.object([
            "future-field": .array([.number(7), .object(["nested": .bool(true)])])
        ])

        let allowed = FakeSyncBridge(capabilities: capabilities)
        let (allowedHost, _, allowedClient, allowedRecorder, _) = try await makePaired(
            bridge: allowed, deviceID: "controller", clientCaps: clientCaps)
        _ = await allowedRecorder.waitFor {
            if case .ready = $0 { return true } else { return false }
        }
        await allowedClient.send(.appRequest(namespace: "com.example.fixture", body: body))
        let forwarded = await poll { await allowed.appRequests }
        #expect(forwarded.first?.0 == SyncAppMessage(
            namespace: "com.example.fixture", body: body))
        #expect(forwarded.first?.1.deviceID == "controller")
        #expect(forwarded.first?.1.deviceName == "Andrew's iPhone")
        #expect(forwarded.first?.1.grantedScope == .control)
        await allowedHost.stop()

        let refused = FakeSyncBridge(capabilities: capabilities)
        let (refusedHost, _, refusedClient, refusedRecorder, _) = try await makePaired(
            bridge: refused, deviceID: "approver", scopeClaim: .approve,
            clientCaps: clientCaps)
        _ = await refusedRecorder.waitFor {
            if case .ready = $0 { return true } else { return false }
        }
        await refusedClient.send(.appRequest(namespace: "com.example.fixture", body: body))
        let error = await refusedRecorder.waitFor {
            if case .wireError = $0 { return true } else { return false }
        }
        guard case .wireError(let wire) = error else {
            Issue.record("expected appRequest scope refusal")
            return
        }
        #expect(wire.code == .unauthorized)
        #expect(await refused.appRequests.isEmpty)
        await refusedHost.stop()
    }

    @Test func reconnectWithPinnedKeyUsesIK() async throws {
        // First pair to populate the store.
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let hostIdentity = DeviceIdentity()
        let phoneIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)

        let listener = ManualListener()
        try await host.start(listener: listener)

        let (c1, s1) = MemoryChannel.pair()
        listener.push(s1)
        let payload = await host.beginPairing()
        let pairClient = SyncClient(
            channel: c1, identity: phoneIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-1", deviceLabel: "iPhone")
        let rec1 = EventRecorder()
        await rec1.consume(pairClient.start())
        _ = await rec1.waitFor { if case .ready = $0 { return true } else { return false } }
        await pairClient.disconnect()

        // Now reconnect over a fresh channel using IK against the pinned host static.
        let (c2, s2) = MemoryChannel.pair()
        listener.push(s2)
        let reconnectClient = SyncClient(
            channel: c2, identity: phoneIdentity, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: "iphone-1", deviceLabel: "iPhone")
        let rec2 = EventRecorder()
        await rec2.consume(reconnectClient.start())
        let ready = await rec2.waitFor { if case .ready = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("no reconnect welcome"); return }
        #expect(welcome.grantedScope == .control)
        await host.stop()
    }
}

/// Owner decision z (tenancy plan §7.1.8, Q6): the host's own local renderer pairs without a sheet. A first pairing made
/// with the secret `beginPairing(localRenderer: true)` minted, over a loopback connection, is pinned as a member and never
/// reaches `decideInboundPairing`; every other first pairing still asks, and a marked code never gives a grant.
@Suite struct LocalRendererPairingTests {
    /// The server end of a `MemoryChannel` pair that reports the peer address a real transport would: the host reads it
    /// from `peerDescription` and the transport tag.
    private final class PeerAddressChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        let peerDescription: String
        let transport: SyncTransportHint?

        init(_ inner: MemoryChannel, peer: String, transport: SyncTransportHint?) {
            self.inner = inner
            self.peerDescription = peer
            self.transport = transport
        }

        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) { inner.send(frame) }
        func close() { inner.close() }
    }

    private struct Rig {
        let host: SyncHost
        let hostIdentity: DeviceIdentity
        let bridge: FakeSyncBridge
        let store: InMemoryPairedDeviceStore
        let listener: ManualListener
    }

    private func makeRig(
        bridge: FakeSyncBridge = FakeSyncBridge(), seed: [PairedDevice] = [],
        hostIdentity: DeviceIdentity = DeviceIdentity()
    ) async throws -> Rig {
        let store = InMemoryPairedDeviceStore(seed: seed)
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)
        return Rig(
            host: host, hostIdentity: hostIdentity, bridge: bridge, store: store,
            listener: listener)
    }

    private func isOutcome(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .ready, .wireError, .failed, .closed: true
        default: false
        }
    }

    /// A renderer-like first pairing with `payload`'s code: it declares kind `windows`, as `nucleic-hostd`'s WinUI front
    /// end does, over a connection that reports `peer`.
    private func join(
        _ rig: Rig, _ payload: PairingPayload, identity: DeviceIdentity = DeviceIdentity(),
        peer: String = "127.0.0.1:50321", transport: SyncTransportHint? = .lan,
        requestedGrants: [DeviceGrant]? = nil, kind: String = "windows"
    ) async -> SyncClient.Event {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        rig.listener.push(PeerAddressChannel(serverChannel, peer: peer, transport: transport))
        let client = SyncClient(
            channel: clientChannel, identity: identity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: identity.hostID,
            deviceLabel: "Local renderer", scopeClaim: .control, deviceKind: kind,
            clientCaps: WireClientCapabilities(mesh: 1, canSyncRoster: true),
            requestedGrants: requestedGrants)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return await recorder.waitFor { self.isOutcome($0) }
    }

    @Test func markedCodeOverLoopbackPinsAMemberWithoutAsking() async throws {
        let rig = try await makeRig()
        let payload = await rig.host.beginPairing(localRenderer: true)
        let renderer = DeviceIdentity()

        let outcome = await join(rig, payload, identity: renderer)
        guard case .ready(let welcome) = outcome else {
            Issue.record("the local renderer was not welcomed: \(outcome)")
            await rig.host.stop(); return
        }
        #expect(welcome.grant == nil)
        #expect(welcome.grantedScope == .control)
        // Never asked: the bridge's pairing path was not reached, whichever of its two entries applies.
        #expect(await rig.bridge.inboundPairingAsks.isEmpty)
        #expect(await rig.bridge.macPairingRequests.isEmpty)
        let pinned = try #require(await rig.store.device(renderer.hostID))
        #expect(!pinned.isGuest)
        #expect(pinned.trust == nil)
        #expect(pinned.grant == nil)
        #expect(pinned.scope == .control)
        // The kind it declared is recorded as declared.
        #expect(pinned.kind.rawValue == "windows")
        #expect(pinned.staticPublicKey == renderer.staticPublicKey)
        // One use: the code and its mark are gone.
        #expect(await rig.host.activePairingSecret() == nil)
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret) == false)
        await rig.host.stop()
    }

    @Test func markedCodeFromAnythingButALoopbackPeerAsks() async throws {
        let rig = try await makeRig()
        await rig.bridge.setApproveMacPairing(false)
        let cases: [(String, SyncTransportHint?)] = [
            ("192.168.1.20:50321", .lan), ("lan", .lan),
            ("127.0.0.1:50321", .relay), ("127.0.0.1:50321", .tailnet),
        ]
        for (peer, transport) in cases {
            let payload = await rig.host.beginPairing(localRenderer: true)
            let before = await rig.bridge.inboundPairingAsks.count
            let outcome = await join(rig, payload, peer: peer, transport: transport)
            guard case .wireError(let wire) = outcome else {
                Issue.record("\(peer) over \(String(describing: transport)) was welcomed: \(outcome)")
                continue
            }
            #expect(wire.message == MeshPairing.declinedMessage)
            #expect(await rig.bridge.inboundPairingAsks.count == before + 1)
            #expect(await rig.store.all().isEmpty)
        }
        await rig.host.stop()
    }

    #if canImport(NIOCore)
    #endif

    @Test func theMarkDoesNotSurviveConsumptionOfTheCode() async throws {
        let rig = try await makeRig()
        let payload = await rig.host.beginPairing(localRenderer: true)
        let first = DeviceIdentity()
        guard case .ready = await join(rig, payload, identity: first) else {
            Issue.record("the first renderer was not welcomed"); await rig.host.stop(); return
        }

        // A second device presenting the same code is not admitted by it: the code is spent, so its
        // handshake finds no pairing in progress, and nothing is pinned for it or asked.
        let second = DeviceIdentity()
        let outcome = await join(rig, payload, identity: second)
        if case .ready = outcome { Issue.record("a spent local renderer code admitted a second device") }
        #expect(await rig.store.device(second.hostID) == nil)
        #expect(await rig.store.all().map(\.deviceID) == [first.hostID])
        #expect(await rig.bridge.inboundPairingAsks.isEmpty)
        await rig.host.stop()
    }

}

/// A punch token is the peer's own, stamped on every probe and RUDP datagram, and must be `PunchWire.tokenLength` (16)
/// bytes. Any connected device can send a `directOffer`, a guest included; before the check, an offer with another
/// length reached `PunchWire.encode`'s precondition through the host's punch engine and killed the process. Now the offer
/// is declined before anything is punched, the connection stays up, and a `directSelect` that follows finds no attempt
/// (a select carries no token: it names one of the host's own candidates).
@Suite struct DirectOfferTokenTests {

    private func decline(_ recorder: EventRecorder) async -> String? {
        let event = await recorder.waitFor {
            switch $0 {
            case .directDecline, .directAnswer, .closed, .failed: true
            default: false
            }
        }
        if case .directDecline(let reason) = event { return reason }
        Issue.record("expected a decline, got \(event)")
        return nil
    }

    @Test func aPeersCandidateListIsBounded() {
        let many = (0..<1_000).map { DirectCandidate(kind: .local, ip: "10.0.\($0 / 256).\($0 % 256)", port: 9) }
        let remoteToken = PunchWire.makeToken()
        var session = PunchSession(
            localToken: PunchWire.makeToken(), remoteToken: remoteToken, remoteCandidates: many)
        let probes = session.handle(.tick)
        #expect(probes.count == PunchSession.maximumRemoteCandidates)
        // The offer's priority order is kept: the first candidates are the ones probed.
        let probe = PunchWire.encode(.punch, token: remoteToken)
        let expected = many.prefix(PunchSession.maximumRemoteCandidates).map {
            PunchSession.Output.send(probe, to: $0.endpoint)
        }
        #expect(probes == expected)
        // Duplicates do not use up the bound.
        var deduped = PunchSession(
            localToken: PunchWire.makeToken(), remoteToken: PunchWire.makeToken(),
            remoteCandidates: Array(repeating: many[0], count: 100) + [many[1]])
        #expect(deduped.handle(.tick).count == 2)
    }
}

/// The plaintext preamble is decoded before any authentication, so its frame is capped
/// (`ConnectionHandler.maximumPreambleBytes`) before the parser sees it. A real preamble is about 108 bytes; one exactly at
/// the cap still connects, one byte over is refused without decoding.
@Suite struct HandshakePreambleCapTests {
    struct NoDeviceID: Error {}

    /// A device ID whose `reconnect` preamble (as `SyncClient` sends it) encodes to exactly `bytes`.
    static func deviceID(preambleBytes bytes: Int) throws -> String {
        for length in max(1, bytes - 64)...bytes {
            let id = String(repeating: "d", count: length)
            if try CBOREncoder().encode(HandshakePreamble(mode: .reconnect, deviceID: id)).count == bytes { return id }
        }
        throw NoDeviceID()
    }

    private func reconnect(preambleBytes bytes: Int) async throws -> (SyncClient.Event, SyncHost) {
        let hostIdentity = DeviceIdentity()
        let device = DeviceIdentity()
        let id = try Self.deviceID(preambleBytes: bytes)
        let pin = PairedDevice(
            deviceID: id, label: "Long", staticPublicKey: device.staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000))
        let host = SyncHost(
            identity: hostIdentity, bridge: FakeSyncBridge(), store: InMemoryPairedDeviceStore(seed: [pin]))
        let listener = ManualListener()
        try await host.start(listener: listener)
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: device, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: id, deviceLabel: "Long")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome = await recorder.waitFor {
            switch $0 {
            case .ready, .wireError, .failed, .closed: true
            default: false
            }
        }
        return (outcome, host)
    }

    @Test func aPreambleOneByteOverTheCapIsRefused() async throws {
        let (outcome, host) = try await reconnect(preambleBytes: ConnectionHandler.maximumPreambleBytes + 1)
        if case .ready = outcome { Issue.record("a preamble over the cap was decoded and welcomed") }
        #expect(await host.connectedDeviceIDs().isEmpty)
        await host.stop()
    }
}
