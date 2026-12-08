import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Mesh P4 remainder: the Mac-side `PeerClient` against a real `SyncHost` over in-memory
/// pipes — pair via a pasted link, IK reconnect, presence, `listPeers` gating, unpair.
@Suite struct PeerClientTests {
    /// One "Mac" end: a SyncHost + scriptable bridge + push-on-demand listener.
    private struct HostEnd {
        let identity = DeviceIdentity()
        let bridge: FakeSyncBridge
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host: SyncHost

        init(
            bridge: FakeSyncBridge, directPathEnabled: Bool? = nil, refusesV2Offers: Bool? = nil
        ) async throws {
            self.bridge = bridge
            self.host = SyncHost(
                identity: identity, bridge: bridge, store: store,
                dedupGrace: .milliseconds(50), directPathEnabled: directPathEnabled,
                refusesV2Offers: refusesV2Offers)
            try await host.start(listener: listener)
        }
    }

    /// Records every candidate while allowing selected opens to fail a fixed number of times.
    /// Used to prove ordering/fallback and the one-shot Relay → proven-LAN promotion.
    private final class ScriptedPeerDialer: PeerDialer, @unchecked Sendable {
        private let inner = LoopbackPeerDialer()
        private let lock = NSLock()
        private var failures: [(endpoint: PeerEndpoint, remaining: Int)]
        private var attempts: [PeerEndpoint] = []

        init(failures: [(PeerEndpoint, Int)] = []) {
            self.failures = failures
        }

        func route(host: String, to listener: ManualListener) {
            inner.route(host: host, to: listener)
        }

        var dialed: [PeerEndpoint] { lock.withLock { attempts } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let shouldFail = lock.withLock { () -> Bool in
                attempts.append(endpoint)
                guard let index = failures.firstIndex(where: {
                    $0.endpoint == endpoint && $0.remaining > 0
                }) else { return false }
                failures[index].remaining -= 1
                return true
            }
            if shouldFail { throw PeerDialError.unreachable("scripted candidate failure") }
            return try await inner.dial(endpoint)
        }
    }

    private func makePeerClient(
        dialer: any PeerDialer, identity: DeviceIdentity = DeviceIdentity(),
        store: any PairedDeviceStore = InMemoryPairedDeviceStore(), label: String = "Mac B",
        discovery: (any PeerDiscovery)? = nil, directEnabled: Bool = false,
        outboundProtocolVersion: Int = SyncProtocol.defaultOutboundVersion,
        candidatePlanner: PeerConnectionCandidatePlanner = PeerConnectionCandidatePlanner(),
        storageAdvertisement: @escaping @Sendable () async ->
            WireHydrangeaStoragePresence? = { nil }
    ) -> (client: PeerClient, identity: DeviceIdentity, store: any PairedDeviceStore) {
        let client = PeerClient(
            identity: identity, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: label,
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: directEnabled,
                outboundProtocolVersion: outboundProtocolVersion),
            discovery: discovery, candidatePlanner: candidatePlanner,
            storageAdvertisement: storageAdvertisement)
        return (client, identity, store)
    }

    /// A failed direct-first attempt falls back to Relay without removing the existing post-Relay
    /// LAN probe. Once that probe proves the endpoint, the next managed pass promotes it once.
    @Test func fallsBackToRelayThenPromotesProvenLAN() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let bIdentity = DeviceIdentity()
        await a.store.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let bStore = InMemoryPairedDeviceStore()
        await bStore.upsert(PairedDevice(
            deviceID: a.identity.hostID, label: "Mac A", staticPublicKey: a.identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.local:41000"),
            relayMembershipToken: "relay-tok-a"))
        let lan = PeerEndpoint.lan(host: "mac-a.local", port: 41000)
        let relay = PeerEndpoint.relay(
            baseURLString: nil, membershipToken: "relay-tok-a")
        let dialer = ScriptedPeerDialer(failures: [(lan, 1)])
        dialer.route(host: "relay-tok-a", to: a.listener)
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(
            dialer: dialer, identity: bIdentity, store: bStore, directEnabled: false)
        _ = await b.start()

        let connected = await poll {
            (await b.presences()).filter { $0.connected && $0.transport == .lan }
        }
        #expect(connected.first?.deviceID == a.identity.hostID)
        try #require(dialer.dialed.count >= 4)
        #expect(dialer.dialed[0] == lan)    // normal direct-first attempt fails
        #expect(dialer.dialed[1] == relay)  // Relay remains the fallback session
        #expect(dialer.dialed[2] == lan)    // post-Relay reachability probe
        #expect(dialer.dialed[3] == lan)    // one-shot promoted authenticated session

        await b.stop()
        await a.host.stop()
    }

    /// A fingerprint-keyed discovery result still grants no trust: if its socket terminates at a
    /// different Noise identity, neither a paired-device pin nor discovery-derived addresses land.
    @Test func failedNoiseOnDiscoveryRouteLeavesPairingStoreUntouched() async throws {
        let impostor = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        _ = await impostor.host.beginPairing()
        let real = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let store = InMemoryPairedDeviceStore()
        let existingIdentity = DeviceIdentity()
        let existingAddresses = PeerAddresses(lanHint: "existing.example:42000")
        await store.upsert(PairedDevice(
            deviceID: existingIdentity.hostID, label: "Existing",
            staticPublicKey: existingIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: existingAddresses))
        let discovered = PeerEndpoint.bonjour(
            serviceName: "impostor", domain: "corp.example.")
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "impostor", to: impostor.listener)
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: real.identity.staticPublicKey)
        let discovery = StubPeerDiscovery(byFingerprint: [fingerprint: [discovered]])
        let (b, _, _) = makePeerClient(dialer: dialer, store: store, discovery: discovery)
        let payload = await real.host.beginPairing(
            lanHost: "unreachable.example", lanPort: 41000)

        await #expect(throws: PeerPairError.unreachable) {
            try await b.pair(with: payload.qrString())
        }
        let records = await store.all()
        #expect(records.count == 1)
        #expect(records.first?.deviceID == existingIdentity.hostID)
        #expect(records.first?.addresses == existingAddresses)

        await real.host.stop()
        await impostor.host.stop()
    }

    /// Pair Mac B to host A via the pasted link, then watch the manage loop reconnect over
    /// IK — and check both sides pinned each other (the symmetric mesh invariant P5 needs).
    @Test func pairsViaPastedLinkAndPinsBothSides() async throws {
        let hostAddresses = PeerAddresses(lanHint: "mac-a.local:41000")
        let bridge = FakeSyncBridge(localAddresses: hostAddresses)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()
        let myAddresses = PeerAddresses(lanHint: "mac-b.local:42000")
        await b.setLocalAddresses(myAddresses)

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        try await b.pair(with: payload.qrString())

        // Host A pinned B as a control-scope mac peer, with B's addresses from its hello.
        let pinnedOnA = await poll { await a.store.all() }
        #expect(pinnedOnA.first?.deviceID == bIdentity.hostID)
        #expect(pinnedOnA.first?.kind == .mac)
        #expect(pinnedOnA.first?.capabilities == .hostAndAgents)
        #expect(pinnedOnA.first?.scope == .control)
        #expect(pinnedOnA.first?.addresses == myAddresses)
        // The accepting side's confirm ran.
        #expect(await bridge.macPairingRequests.first?.deviceID == bIdentity.hostID)

        // B pinned A symmetrically: A's hostID, the Noise-verified key, A's welcome addresses.
        let pinnedOnB = await poll { await bStore.all() }
        #expect(pinnedOnB.first?.deviceID == a.identity.hostID)
        #expect(pinnedOnB.first?.staticPublicKey == a.identity.staticPublicKey)
        #expect(pinnedOnB.first?.kind == .mac)
        #expect(pinnedOnB.first?.addresses?.lanHint == hostAddresses.lanHint)
        #expect(pinnedOnB.first?.addresses?.tailnet == hostAddresses.tailnet)
        #expect(pinnedOnB.first?.addresses?.relayRoomID == hostAddresses.relayRoomID)

        // The manage loop re-dials over IK and reports a live LAN connection.
        let connected = await poll {
            (await b.presences()).filter { $0.connected && $0.transport == .lan }
        }
        #expect(connected.first?.deviceID == a.identity.hostID)
        #expect(connected.first?.grantedScope == .control)
        #expect(await a.host.connectedDeviceIDs() == [bIdentity.hostID])

        await b.stop()
        await a.host.stop()
    }

    /// Regression (Hydrangea Cloud runner): pairing over a *relay-only* code — no LAN, no tailnet,
    /// exactly a headless cloud runner — must leave the manage loop able to reconnect over the relay.
    /// `pin()` seeds the paired record with the code's relay membership token, so the reconnect has an
    /// endpoint to dial; without that seed the loop finds zero endpoints and the runner stays
    /// paired-but-never-connected, so mesh dispatch never sees it and the chat parks forever while
    /// containers pile up.
    @Test func pairsOverRelayOnlyCodeAndReconnects() async throws {
        // Host A advertises no direct address (a cloud runner is relay-only).
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "relay-tok-runner", to: a.listener)  // loopback routes relay by token
        let (b, bIdentity, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        // A relay-only pairing payload: the sole connection hint is the relay membership.
        let payload = await a.host.beginPairing(
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-tok-runner"))
        try await b.pair(with: payload.qrString())

        // The manage loop re-dials over the relay and reports a live connection — impossible unless
        // the relay token was persisted at pin time.
        let connected = await poll {
            (await b.presences()).filter { $0.connected && $0.transport == .relay }
        }
        #expect(connected.first?.deviceID == a.identity.hostID)
        #expect(dialer.dialed.contains(.relay(baseURLString: nil, membershipToken: "relay-tok-runner")))

        // The pin carries the relay bootstrap for future reconnects too.
        let pinned = await poll {
            (await bStore.all()).filter { $0.relayMembershipToken == "relay-tok-runner" }
        }
        #expect(pinned.first?.deviceID == a.identity.hostID)
        #expect(await a.host.connectedDeviceIDs() == [bIdentity.hostID])

        await b.stop()
        await a.host.stop()
    }

    /// A candidate that opens a socket but fails Noise authentication is not ceremony-terminal;
    /// pairing continues to the next candidate, which must authenticate against the payload key.
    @Test func pairingAuthenticationFailureFallsThroughToNextCandidate() async throws {
        let impostor = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        _ = await impostor.host.beginPairing(lanHost: "impostor.local", lanPort: 41000)
        let real = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "impostor.local", to: impostor.listener)
        dialer.route(host: "100.64.0.10", to: real.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await real.host.beginPairing(
            lanHost: "impostor.local", lanPort: 41000,
            tailnetHost: "100.64.0.10", tailnetPort: SyncTransportSetting.tailnetPort)
        try await b.pair(with: payload.qrString())

        #expect(Array(dialer.dialed.prefix(2)) == [
            .lan(host: "impostor.local", port: 41000),
            .tailnet(host: "100.64.0.10", port: SyncTransportSetting.tailnetPort),
        ])
        #expect(await bStore.all().first?.deviceID == real.identity.hostID)

        await b.stop()
        await real.host.stop()
        await impostor.host.stop()
    }

    /// A dropped connection is redialed: presence goes down, then comes back on its own.
    @Test func reconnectsAfterTheChannelDrops() async throws {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        try await b.pair(with: payload.qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        // Sever the live pipe; the manage loop should dial a fresh one after backoff.
        let before = dialer.dialed.count
        dialer.lastChannel?.close()
        let reconnected = await poll(timeout: .seconds(5)) {
            (await b.presences()).filter { $0.connected && dialer.dialed.count > before }
        }
        #expect(!reconnected.isEmpty)

        await b.stop()
        await a.host.stop()
    }

    /// The receive side is gated on the same negotiated bit as the send side: a link that never
    /// agreed to route app messages carries none, in either direction.
    ///
    /// End-to-end this asserts the composite property — a host with the bit off opens no outbound
    /// app-event stream, so nothing is pushed and nothing is handled. The client-side gate is the
    /// second half of that: it also refuses an `.appEvent` frame from a host that sends one anyway.
    @Test func refusesAppEventsOnALinkThatNeverNegotiatedRouting() async throws {
        actor AppSink {
            private(set) var values: [(String, JSONValue, String)] = []
            func record(_ namespace: String, _ body: JSONValue, _ peer: String) {
                values.append((namespace, body, peer))
            }
        }
        // Same fixture as the routing test above, minus `canRouteAppMessages`.
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: []),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, _) = makePeerClient(dialer: dialer)
        let sink = AppSink()
        await b.setAppMessageHandler { namespace, body, peer in
            await sink.record(namespace, body, peer)
        }
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        await bridge.pushAppEvent(
            SyncAppMessage(namespace: "com.example.fixture", body: .object([:])),
            to: bIdentity.hostID)
        // Traffic the link *does* carry, so "nothing arrived" is a settled result rather than a
        // race with delivery: B's roster reaching the host means the connection is fully up.
        _ = await poll { (await bridge.receivedRosters).isEmpty ? [] : [true] }

        #expect(await bridge.appEventSubscriberCount() == 0)
        #expect(await sink.values.isEmpty)

        await b.stop()
        await a.host.stop()
    }

    /// Opening a peer Mac's session subscribes over the mesh and streams its transcript snapshot back
    /// — the foundation of viewing/controlling a remote chat.
    @Test func opensAndStreamsARemoteSession() async throws {
        let sid = SessionID(rawValue: "s1")
        func summary() -> WireSessionSummary {
            WireSessionSummary(
                sessionID: sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode,
                status: .running, title: "auth", branch: "nucleic/auth", lastSeq: 1, diffStat: nil,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let snap = SessionSnapshot(
            summary: summary(),
            recentEvents: [AgentEvent(
                sessionID: sid, seq: 1, at: Date(timeIntervalSince1970: 1_700_000_000),
                backend: .claudeCode, nativeType: nil,
                kind: .userText(TextChunk(messageID: "u1", text: "hi", isPartial: false)))],
            pendingApprovals: [], cursor: 1)
        let bridge = FakeSyncBridge(
            sessions: [summary()], snapshots: [sid: snap],
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        let stream = await b.openRemoteSession(sid, on: a.identity.hostID)
        // Race the first snapshot against a timeout so a miss fails fast instead of hanging.
        let gotSnapshot = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await update in stream {
                    if case .snapshot(let s) = update, s.summary.sessionID == sid { return true }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(3)); return false }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        #expect(gotSnapshot)

        await b.closeRemoteSession()
        await b.stop()
        await a.host.stop()
    }

    /// §7.2 / §7.4 step 1: a build that *emits* a newer dialect must still reach a host that
    /// predates dialect negotiation, on both the pairing and the reconnect leg.
    ///
    /// Such a host rejects the plaintext preamble inside its own handshake stage, where no secure
    /// session exists yet — so it cannot seal the `.protocolVersion` error it raises, and the
    /// dialing side observes nothing but a closed channel. `LegacyOnlyPeerDialer` reproduces that
    /// exactly. The redial therefore keys off "the handshake died while we offered better than
    /// v1", not off a decoded rejection frame, which the deployed fleet never sends.
    @Test func aNewerDialectFallsBackToV1AgainstAHostThatPredatesNegotiation() async throws {
        let hostAddresses = PeerAddresses(lanHint: "mac-a.local:41000")
        let bridge = FakeSyncBridge(localAddresses: hostAddresses)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LegacyOnlyPeerDialer()  // admits v1 only, like the deployed fleet
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, bStore) = makePeerClient(
            dialer: dialer, outboundProtocolVersion: SyncProtocol.version)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        // The ceremony completes even though its first attempt is refused pre-session.
        try await b.pair(with: payload.qrString())
        #expect(await bStore.all().first?.deviceID == a.identity.hostID)
        #expect(await a.store.all().first?.deviceID == bIdentity.hostID)

        // …and the IK reconnect leg makes the same fallback, so the peer ends up live.
        let connected = await poll { (await b.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == a.identity.hostID)

        // Every attempt led with v2 and settled on v1, and the pairing leg alone proves the
        // fallback is per-endpoint rather than a one-time global downgrade.
        let offered = dialer.offeredVersions
        #expect(offered.prefix(2) == [SyncProtocol.version, SyncProtocol.legacyVersion])
        #expect(offered.contains(SyncProtocol.version))
        #expect(offered.filter { $0 == SyncProtocol.legacyVersion }.count >= 2)

        await b.stop()
        await a.host.stop()
    }

}

// MARK: - Dial failures (atlas 2026-10-28: "Connection refused" was discarded by `try?`)

@Suite struct PeerClientDialFailureTests {

    @Test func anEndpointDescriptionNeverCarriesTheRelayToken() {
        let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "s3cret-token")
        #expect(relay.dialDescription == "relay")
        #expect(PeerEndpoint.lan(host: "192.168.1.5", port: 43763).dialDescription
            == "lan 192.168.1.5:43763")
    }

    // MARK: Redial damping (Canary 1025)

}
