import Foundation
import Testing
import HydrangeaProtocol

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

        init(bridge: FakeSyncBridge) async throws {
            self.bridge = bridge
            self.host = SyncHost(
                identity: identity, bridge: bridge, store: store,
                dedupGrace: .milliseconds(50))
            try await host.start(listener: listener)
        }
    }

    private func makePeerClient(
        dialer: any PeerDialer, identity: DeviceIdentity = DeviceIdentity(),
        store: any PairedDeviceStore = InMemoryPairedDeviceStore(), label: String = "Mac B",
        discovery: (any PeerLANBrowsing)? = nil, directEnabled: Bool = false,
        outboundProtocolVersion: Int = SyncProtocol.defaultOutboundVersion
    ) -> (client: PeerClient, identity: DeviceIdentity, store: any PairedDeviceStore) {
        let client = PeerClient(
            identity: identity, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: label,
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: directEnabled,
                outboundProtocolVersion: outboundProtocolVersion),
            discovery: discovery)
        return (client, identity, store)
    }

    /// Relay is the immediate baseline even when a valid LAN address is known. Once authenticated,
    /// the client probes LAN without dropping Relay, then promotes the session to that proven path.
    @Test func connectsRelayFirstThenPromotesToLAN() async throws {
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
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "relay-tok-a", to: a.listener)
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(
            dialer: dialer, identity: bIdentity, store: bStore, directEnabled: false)
        _ = await b.start()

        let connected = await poll {
            (await b.presences()).filter { $0.connected && $0.transport == .lan }
        }
        #expect(connected.first?.deviceID == a.identity.hostID)
        #expect(dialer.dialed.count >= 3)
        #expect(dialer.dialed[0] == .relay(
            baseURLString: nil, membershipToken: "relay-tok-a"))
        #expect(dialer.dialed[1] == .lan(host: "mac-a.local", port: 41000)) // reachability probe
        #expect(dialer.dialed[2] == .lan(host: "mac-a.local", port: 41000)) // promoted session

        await b.stop()
        await a.host.stop()
    }

    /// A peer already known to us but with no dialable direct address (its LAN port churned and no
    /// tailnet) still reconnects over the relay room, using the membership token it issued us. This
    /// is the port-independent healing path for a mesh that no live LAN connection could bootstrap.
    @Test func dialsPeerOverRelayWhenDirectAddressIsStale() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let bIdentity = DeviceIdentity()
        // A must already pin B for B's IK reconnect to be accepted.
        await a.store.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        // B knows A only by its relay membership — no LAN hint, no tailnet.
        let bStore = InMemoryPairedDeviceStore()
        await bStore.upsert(PairedDevice(
            deviceID: a.identity.hostID, label: "Mac A", staticPublicKey: a.identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "relay-tok-a"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "relay-tok-a", to: a.listener)  // loopback routes relay by its token
        let (b, _, _) = makePeerClient(dialer: dialer, identity: bIdentity, store: bStore)
        _ = await b.start()

        let connected = await poll {
            (await b.presences()).filter { $0.connected && $0.transport == .relay }
        }
        #expect(connected.first?.deviceID == a.identity.hostID)
        #expect(dialer.dialed.contains(.relay(baseURLString: nil, membershipToken: "relay-tok-a")))

        await b.stop()
        await a.host.stop()
    }

    /// Bonjour rediscovery beats a stale stored hint: a peer advertising on the LAN is dialed at its
    /// live endpoint (resolved by fingerprint) *before* the stored `lanHint`, so a Mac that
    /// relaunched onto a new OS-assigned port reconnects without waiting for any hint refresh.
    @Test func prefersBonjourEndpointOverStoredHint() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let bIdentity = DeviceIdentity()
        await a.store.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        // B's stored hint points at A's dead old port; only Bonjour reaches A's live listener.
        let bStore = InMemoryPairedDeviceStore()
        await bStore.upsert(PairedDevice(
            deviceID: a.identity.hostID, label: "Mac A", staticPublicKey: a.identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a-old.local:40000")))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a-live", to: a.listener)  // the Bonjour service name resolves here
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: a.identity.staticPublicKey)
        let discovery = StubLANBrowser(byFingerprint: [
            fingerprint: .bonjour(serviceName: "mac-a-live", domain: "local.")])
        let (b, _, _) = makePeerClient(
            dialer: dialer, identity: bIdentity, store: bStore, discovery: discovery)
        _ = await b.start()

        let connected = await poll { (await b.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == a.identity.hostID)
        // Bonjour was tried first (inserted ahead of the stale stored hint).
        #expect(dialer.dialed.first == .bonjour(serviceName: "mac-a-live", domain: "local."))

        await b.stop()
        await a.host.stop()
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
        #expect(pinnedOnB.first?.addresses == hostAddresses)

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

    /// Reconnection after a relaunch onto a fresh LAN port: once a Mac's dialable address
    /// changes (its `.any` listener binds a new ephemeral port every launch), the app refreshes
    /// the peer client's local addresses, and every *connected* sibling must relearn them — the
    /// only way it can dial this Mac back. Regression for the mesh bug where a Mac that quit and
    /// reopened kept being dialed at its dead old port and never reconnected.
    @Test func connectedHostRelearnsRefreshedLocalAddress() async throws {
        // The host must advertise `canUpdateAddresses` for the mid-connection refresh push.
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canUpdateAddresses: true),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, _) = makePeerClient(dialer: dialer)
        _ = await b.start()
        await b.setLocalAddresses(PeerAddresses(lanHint: "mac-b.local:42000"))

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        try await b.pair(with: payload.qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        // The host pinned B at the port it first advertised.
        let firstPin = await poll {
            (await a.store.all()).filter {
                $0.deviceID == bIdentity.hostID && $0.addresses?.lanHint == "mac-b.local:42000"
            }
        }
        #expect(!firstPin.isEmpty)

        // B's LAN port changes (as on a relaunch) and the app pushes the refreshed address —
        // the connected host must converge to it so a redial lands on the live port.
        await b.setLocalAddresses(PeerAddresses(lanHint: "mac-b.local:49999"))
        let relearned = await poll {
            (await a.store.all()).filter {
                $0.deviceID == bIdentity.hostID && $0.addresses?.lanHint == "mac-b.local:49999"
            }
        }
        #expect(!relearned.isEmpty)

        await b.stop()
        await a.host.stop()
    }

    /// Fleet-gate ingestion, dial side (SDK design §7.1.1, §7.4 steps 2/5). The host's `Welcome`
    /// carries the capability and the dialing Mac must write it to the **durable** row, because
    /// the gate asks whether a device *has been seen* advertising a v2 opener. A readout that
    /// only held while the peer was connected would answer a different and useless question —
    /// a Mac that is off today is exactly the one whose shards would be stranded.
    @Test func outboundWelcomeRecordsPeerWireObservation() async throws {
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canOpenSealedV2: true,
                canRestoreHydrangeaRetainedRootsV1: true),
            releaseChannel: .canary,
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())

        let pinned = await poll {
            (await bStore.all()).filter { $0.wireObservation?.canOpenSealedV2At != nil }
        }
        let observation = try #require(pinned.first?.wireObservation)
        #expect(observation.lastAdvertisedCanOpenSealedV2)
        #expect(observation.maxDecodableWireDialect == SyncProtocol.version)
        // Ceiling and selection are deliberately separate fields: this run negotiates the legacy
        // dialect while the host can decode v2, and collapsing them would report the fleet as
        // v1-only forever — the exact reading §7.4 step 2 needs to be able to disprove.
        #expect(observation.negotiatedWireDialect == SyncProtocol.defaultOutboundVersion)
        #expect(observation.channel == .canary)
        // The retention capability rides the same `Welcome` and lands in the same durable row by
        // the same sticky rule — the dial side's mirror of the accept side's `Hello` ingestion.
        #expect(observation.canRestoreHydrangeaRetainedRootsV1At != nil)
        #expect(observation.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1)

        await b.stop()
        await a.host.stop()
    }

    /// Truthful advertisement, dial side. A Mac/cloud build links the retained-root machinery, so
    /// every `Hello` it sends says so — and it is stated *here*, in the overlay, rather than on
    /// the protocol type's memberwise default, because the default has to stay honest-`false` for
    /// the protocol-only clients (iOS, `nucleic-smoke`) that link no restore path at all.
    ///
    /// Both halves matter and neither is observable from the other: default the field `true` and
    /// a phone lies about honoring pinned restore roots, which is the direction with no undo;
    /// forget it here and a host that does honor them reads as regressed.
    @Test func dialClientCapsAdvertiseRetainedRootRestore() {
        let config = PeerClient.Config(deviceID: "mac-b", deviceLabel: "Mac B")
        #expect(config.clientCaps.canRestoreHydrangeaRetainedRootsV1)
        #expect(config.clientCaps.canOpenSealedV2)

        // The shape a protocol-only client builds — no overlay, no restore path, honest `false`.
        #expect(WireClientCapabilities(mesh: 1).canRestoreHydrangeaRetainedRootsV1 == false)
    }

    /// `listPeers` is sent only when the welcome advertised `canListPeers` — the capability
    /// gate that keeps a new verb off old hosts.
    @Test func listPeersFollowsTheAdvertisedCapability() async throws {
        let peers = [PeerSummary(deviceID: "iphone-9", label: "iPhone", kind: .iphone)]

        // A host that advertises the capability gets asked, and presence carries the answer.
        let advertising = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canListPeers: true),
            peers: peers,
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: advertising)
        let dialerA = LoopbackPeerDialer()
        dialerA.route(host: "mac-a.local", to: a.listener)
        let (clientA, _, _) = makePeerClient(dialer: dialerA)
        _ = await clientA.start()
        try await clientA.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
        let withPeers = await poll { (await clientA.presences()).flatMap(\.remotePeers) }
        #expect(withPeers == peers)
        await clientA.stop()
        await a.host.stop()

        // A host that does NOT advertise it is never asked.
        let silent = FakeSyncBridge(
            peers: peers,  // it would have an answer — but must never be asked
            localAddresses: PeerAddresses(lanHint: "mac-c.local:41000"))
        let c = try await HostEnd(bridge: silent)
        let dialerC = LoopbackPeerDialer()
        dialerC.route(host: "mac-c.local", to: c.listener)
        let (clientC, _, _) = makePeerClient(dialer: dialerC)
        _ = await clientC.start()
        try await clientC.pair(with: (await c.host.beginPairing(lanHost: "mac-c.local", lanPort: 41000)).qrString())
        _ = await poll { (await clientC.presences()).filter(\.connected) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await silent.peerSummariesCalls == 0)
        #expect(await clientC.presences().flatMap(\.remotePeers).isEmpty)
        await clientC.stop()
        await c.host.stop()
    }

    /// Mesh "join": on connect, both ends exchange rosters over the wire when both advertise
    /// `canSyncRoster` — the host pushes its group view to the peer (so a device that scanned a
    /// *different* member learns everyone), and the peer pushes its own back (so the host merges it).
    @Test func exchangesRosterOnConnectWhenBothAdvertise() async throws {
        actor RosterSink {
            private(set) var pushes: [MeshRosterPush] = []
            func record(_ p: MeshRosterPush) { pushes.append(p) }
        }
        // A serves a roster naming a third Mac C — as if A↔C were already a group.
        let cIdentity = DeviceIdentity()
        let memberC = MeshMember(
            deviceID: cIdentity.hostID, label: "Mac C", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: cIdentity.staticPublicKey,
            addresses: PeerAddresses(lanHint: "c.local:7000"),
            pairedAt: Date(timeIntervalSince1970: 100))
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setRosterToServe(MeshRosterPush(members: [memberC]))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        let sink = RosterSink()
        await b.setMeshRosterHandler { push, _ in await sink.record(push) }
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())

        // B received A's roster naming C.
        let sawC = await poll {
            (await sink.pushes).flatMap(\.members).contains { $0.deviceID == cIdentity.hostID } ? [true] : []
        }
        #expect(!sawC.isEmpty)
        // A received B's roster back (B's store holds A after pairing).
        let hostGotRoster = await poll { (await bridge.receivedRosters).isEmpty ? [] : [true] }
        #expect(!hostGotRoster.isEmpty)

        await b.stop()
        await a.host.stop()
    }

    /// Mesh casting over a real PeerClient↔SyncHost pair: the dial subscribes with the
    /// provider's cursors (covering every held origin), the host's catch-up batches and live
    /// casts route into the ingest handler, tagged with the peer's deviceID.
    @Test func subscribesToPeerCastsAndRoutesThemToTheHandler() async throws {
        actor CastSink {
            private(set) var events: [(PeerClient.PeerCastEvent, String)] = []
            func record(_ e: PeerClient.PeerCastEvent, _ from: String) { events.append((e, from)) }
        }
        let originC = String(repeating: "cc", count: 32)
        let catchUp = CastCatchUp(
            originHostID: originC, channel: "activity", mode: .stream, batchIndex: 0,
            casts: [WireCast(
                originHostID: originC, channel: "activity", castSeq: 3, mode: .stream,
                typeID: "t.v1", payload: Data([3]), sentAt: Date(timeIntervalSince1970: 1))],
            complete: true, tipSeq: 3)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canCast: true),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setCastCatchUp(
            tips: [CastTip(originHostID: originC, channel: "activity", mode: .stream, tipSeq: 3, floorSeq: 1)],
            batches: ["\(originC)/activity": [catchUp]])
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        let sink = CastSink()
        await b.setCastHandlers(
            cursors: {
                [CastCursor(originHostID: originC, channel: "activity", afterSeq: 2)]
            },
            ingest: { event, from in await sink.record(event, from) })
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())

        // The catch-up batch arrived, tagged with A's deviceID, and A saw B's cursor.
        let received = await poll { await sink.events }
        guard case .catchUp(let got) = received.first?.0 else {
            Issue.record("no catch-up routed"); return
        }
        #expect(got == catchUp)
        #expect(received.first?.1 == a.identity.hostID)
        let requests = await poll { await bridge.castCatchUpRequests }
        #expect(requests.first?.afterSeq == 2)

        // A live cast pushed by A lands too.
        let live = WireCast(
            originHostID: originC, channel: "activity", castSeq: 4, mode: .stream,
            typeID: "t.v1", payload: Data([4]), sentAt: Date(timeIntervalSince1970: 2))
        await bridge.push(.casts([live]))
        let all = await poll {
            (await sink.events).filter { if case .live = $0.0 { return true } else { return false } }
        }
        guard case .live(let liveCasts) = all.first?.0 else {
            Issue.record("no live cast routed"); return
        }
        #expect(liveCasts == [live])

        await b.stop()
        await a.host.stop()
    }

    /// Mesh session sync: a peer's session list mirrors into presence on connect, stays live via the
    /// host's `.sessionUpdated` broadcasts, and leaves the view when the peer is forgotten.
    @Test func mirrorsPeerSessionsAndClearsOnLeave() async throws {
        func summary(_ id: String, status: SessionStatus = .running) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
                backend: .claudeCode, status: status, title: "chat-\(id)", branch: "nucleic/\(id)",
                lastSeq: 5, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let bridge = FakeSyncBridge(
            sessions: [summary("s1"), summary("s2")],
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setDashboard(DashboardSnapshot(
            counts: DashboardCounts(projects: 2, chats: 5, activeChats: 1, messages: 20, activeDays: 3, tokens: 1000),
            activity: [], projects: [], todos: [], usage: nil, statusFeeds: []))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())

        // The peer's session list mirrors into presence.
        let synced = await poll { (await b.presences()).filter { $0.connected && $0.sessions.count == 2 } }
        #expect(Set(synced.first?.sessions.map(\.sessionID.rawValue) ?? []) == ["s1", "s2"])
        // …and so does its dashboard (for the union stats).
        let dashed = await poll { (await b.presences()).filter { $0.dashboard?.counts.chats == 5 } }
        #expect(dashed.first?.dashboard?.counts.tokens == 1000)

        // A live broadcast from the host adds a session (the host fans it to every client).
        await bridge.push(.sessionUpdated(summary("s3", status: .awaitingApproval)))
        let grew = await poll { (await b.presences()).filter { $0.sessions.count == 3 } }
        #expect(grew.first?.sessions.contains { $0.sessionID.rawValue == "s3" } == true)

        // Leaving (forgetting the peer) removes it — and its sessions — from the mesh view.
        await b.unpair(a.identity.hostID)
        let gone = await poll { (await b.presences()).isEmpty ? ["gone"] : [] }
        #expect(gone == ["gone"])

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

    /// Unpair stops dialing, drops the pin, and the host sees the connection go away.
    @Test func unpairForgetsThePeerAndDisconnects() async throws {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        await b.unpair(a.identity.hostID)
        #expect(await bStore.all().isEmpty)
        let gone = await poll(timeout: .seconds(5)) { () -> [String] in
            let ids = await a.host.connectedDeviceIDs()
            return ids.isEmpty ? ["gone"] : []
        }
        #expect(gone == ["gone"])
        #expect(await b.presences().isEmpty)

        await b.stop()
        await a.host.stop()
    }

    /// The accepting Mac's user declining the confirm surfaces as a typed, readable error.
    @Test func hostDeclineSurfacesAsPairError() async throws {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setApproveMacPairing(false)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        await #expect(throws: PeerPairError.declined("pairing declined on the host")) {
            try await b.pair(with: payload.qrString())
        }
        #expect(await bStore.all().isEmpty)
        #expect(await a.store.all().isEmpty)

        await b.stop()
        await a.host.stop()
    }

    @Test func pastingYourOwnCodeIsRejected() async throws {
        let dialer = LoopbackPeerDialer()
        let identity = DeviceIdentity()
        let (b, _, _) = makePeerClient(dialer: dialer, identity: identity)
        let ownPayload = PairingPayload(
            hostName: "Mac B", hostStaticKey: identity.staticPublicKey,
            pairingSecret: PairingPayload.freshSecret(), lanHost: "mac-b.local", lanPort: 1)
        await #expect(throws: PeerPairError.selfPairing) {
            try await b.pair(with: ownPayload.qrString())
        }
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

    /// The fallback must not cost a dial on the overwhelmingly common path. A client already
    /// emitting v1 has nothing to downgrade to, so `shouldRetryAtLegacyVersion()` stays false and
    /// each endpoint is dialed exactly once — including when the failure is a genuine rejection.
    @Test func aV1DialNeverSpendsAFallbackAttempt() async throws {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LegacyOnlyPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(
            dialer: dialer, outboundProtocolVersion: SyncProtocol.legacyVersion)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        try await b.pair(with: payload.qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        #expect(dialer.offeredVersions.allSatisfy { $0 == SyncProtocol.legacyVersion })

        await b.stop()
        await a.host.stop()
    }

    @Test func garbageCodeIsRejectedWithoutDialing() async throws {
        let dialer = LoopbackPeerDialer()
        let (b, _, _) = makePeerClient(dialer: dialer)
        await #expect(throws: PeerPairError.invalidCode) {
            try await b.pair(with: "not a pairing link")
        }
        #expect(dialer.dialed.isEmpty)
    }

    /// Endpoint derivation: lanHint parses host:port (incl. bracketed IPv6); tailnet rides
    /// the fixed sync port; empty addresses yield nothing.
    @Test func endpointDerivation() {
        let both = PeerClient.endpoints(for: PeerAddresses(lanHint: "10.0.0.4:51000", tailnet: "100.64.0.9"))
        #expect(both == [
            .lan(host: "10.0.0.4", port: 51000),
            .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
        ])
        let v6 = PeerClient.endpoints(for: PeerAddresses(lanHint: "[fe80::1]:51000"))
        #expect(v6 == [.lan(host: "fe80::1", port: 51000)])
        #expect(PeerClient.endpoints(for: nil).isEmpty)
        #expect(PeerClient.endpoints(for: PeerAddresses()).isEmpty)
        #expect(PeerClient.endpoints(for: PeerAddresses(lanHint: "no-port")).isEmpty)
    }

    @Test func pairingEndpointDerivationIsRelayFirst() {
        let payload = PairingPayload(
            hostName: "Mac A", hostStaticKey: Data(repeating: 1, count: 32),
            pairingSecret: Data(repeating: 2, count: 32),
            lanHost: "10.0.0.4", lanPort: 51000,
            tailnetHost: "100.64.0.9", tailnetPort: SyncTransportSetting.tailnetPort,
            relayMembershipToken: "relay-token")
        #expect(PeerClient.endpoints(fromPayload: payload) == [
            .relay(baseURLString: nil, membershipToken: "relay-token"),
            .lan(host: "10.0.0.4", port: 51000),
            .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
        ])
    }
}
