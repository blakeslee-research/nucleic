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

    /// In-memory routing that reports the candidate's transport on both channel ends, matching
    /// real Relay channels so `SyncHost` and `PeerClient` install their multipath wrappers.
    private final class TransportAwarePeerDialer: PeerDialer, @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: ManualListener] = [:]
        private var attempts: [PeerEndpoint] = []

        func route(host: String, to listener: ManualListener) {
            lock.withLock { routes[host] = listener }
        }

        var dialed: [PeerEndpoint] { lock.withLock { attempts } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let host = switch endpoint {
            case .lan(let host, _), .tailnet(let host, _): host
            case .bonjour(let serviceName, _): serviceName
            case .relay(_, let membershipToken): membershipToken
            }
            let listener = lock.withLock { () -> ManualListener? in
                attempts.append(endpoint)
                return routes[host]
            }
            guard let listener else { throw PeerDialError.unreachable("no route to \(host)") }
            let channels = MemoryChannel.pair(transport: endpoint.transport)
            listener.push(channels.server)
            return channels.client
        }
    }

    /// A local STUN responder keeps the Relay → Direct regression deterministic and offline.
    private final class StunResponder: @unchecked Sendable {
        let port: UInt16
        private let socket: UDPSocket
        private let task: Task<Void, Never>

        init() throws {
            let socket = try UDPSocket(port: 0, ipv6: false)
            self.socket = socket
            self.port = socket.localPort
            self.task = Task {
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    guard let packet = try? await socket.receive(
                        deadline: clock.now + .seconds(30))
                    else { continue }
                    guard packet.data.count >= 20 else { continue }
                    let transactionID = Data(packet.data.suffix(12))
                    var response = Data([0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42])
                    response += transactionID
                    response += Data([0x00, 0x20, 0x00, 0x08])
                    let xorPort = packet.from.port ^ UInt16(StunMessage.magicCookie >> 16)
                    response += Data([0x00, 0x01, UInt8(xorPort >> 8), UInt8(xorPort & 0xFF)])
                    let octets = packet.from.ip.split(separator: ".").compactMap { UInt8($0) }
                    response += Data(zip(octets, [0x21, 0x12, 0xA4, 0x42]).map(^))
                    try? socket.send(response, to: packet.from)
                }
            }
        }

        func stop() {
            task.cancel()
            socket.closeSocket()
        }
    }

    private final class BufferedOutboundChannel: FrameChannel, @unchecked Sendable {
        let peerDescription: String
        let transport: SyncTransportHint?
        private let base: MemoryChannel
        private let lock = NSLock()
        private var paused = false
        private var buffered: [Data] = []

        init(base: MemoryChannel) {
            self.base = base
            peerDescription = base.peerDescription
            transport = base.transport
        }

        func frames() -> AsyncStream<Data> { base.frames() }

        func send(_ frame: Data) {
            let forward = lock.withLock { () -> Bool in
                guard paused else { return true }
                buffered.append(frame)
                return false
            }
            if forward { base.send(frame) }
        }

        func close() { base.close() }

        func pause() {
            lock.withLock {
                buffered.removeAll()
                paused = true
            }
        }

        func resume() {
            let frames = lock.withLock { () -> [Data] in
                paused = false
                let frames = buffered
                buffered.removeAll()
                return frames
            }
            for frame in frames { base.send(frame) }
        }

        var bufferedCount: Int { lock.withLock { buffered.count } }
    }

    private final class BufferedOutboundDialer: PeerDialer, @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: ManualListener] = [:]
        private var channel: BufferedOutboundChannel?

        func route(host: String, to listener: ManualListener) {
            lock.withLock { routes[host] = listener }
        }

        var lastChannel: BufferedOutboundChannel? { lock.withLock { channel } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let host = switch endpoint {
            case .lan(let host, _), .tailnet(let host, _): host
            case .bonjour(let serviceName, _): serviceName
            case .relay(_, let membershipToken): membershipToken
            }
            guard let listener = lock.withLock({ routes[host] }) else {
                throw PeerDialError.unreachable("no buffered route")
            }
            let pair = MemoryChannel.pair()
            let wrapped = BufferedOutboundChannel(base: pair.client)
            lock.withLock { channel = wrapped }
            listener.push(pair.server)
            return wrapped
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

    /// Direct-first planning does not turn the post-Relay STUN path into an initial candidate:
    /// a Relay-only reconnect establishes Relay, then the existing driver migrates the live mux.
    @Test func relaySuccessStillUpgradesThroughDirectDriver() async throws {
        let stun = try StunResponder()
        setenv("NUCLEIC_STUN_SERVERS", "127.0.0.1:\(stun.port)", 1)
        defer {
            unsetenv("NUCLEIC_STUN_SERVERS")
            stun.stop()
        }

        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [.session, .toolName],
                canDirectConnect: true),
            localAddresses: nil)
        let a = try await HostEnd(bridge: bridge, directPathEnabled: true)
        let bIdentity = DeviceIdentity()
        await a.store.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let bStore = InMemoryPairedDeviceStore()
        await bStore.upsert(PairedDevice(
            deviceID: a.identity.hostID, label: "Mac A", staticPublicKey: a.identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "relay-direct"))
        let relay = PeerEndpoint.relay(
            baseURLString: nil, membershipToken: "relay-direct")
        let dialer = TransportAwarePeerDialer()
        dialer.route(host: "relay-direct", to: a.listener)
        let (b, _, _) = makePeerClient(
            dialer: dialer, identity: bIdentity, store: bStore, directEnabled: true)
        _ = await b.start()

        let upgraded = await poll(timeout: .seconds(20)) {
            (await b.presences()).filter { $0.connected && $0.transport == .direct }
        }
        #expect(upgraded.first?.deviceID == a.identity.hostID)
        #expect(dialer.dialed == [relay])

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
        let discovery = LANBrowsingDiscovery(StubLANBrowser(byFingerprint: [
            fingerprint: .bonjour(serviceName: "mac-a-live", domain: "local.")]))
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

    /// Pairing uses the payload's authenticated host-key fingerprint for the same live-discovery
    /// lookup as reconnect, and the live Bonjour route precedes the payload's stale LAN hint.
    @Test func pairingPrefersLiveBonjourOverPayloadLAN() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a-live", to: a.listener)
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: a.identity.staticPublicKey)
        let discovery = LANBrowsingDiscovery(StubLANBrowser(byFingerprint: [
            fingerprint: .bonjour(serviceName: "mac-a-live", domain: "local."),
        ]))
        let (b, _, bStore) = makePeerClient(dialer: dialer, discovery: discovery)
        _ = await b.start()

        let payload = await a.host.beginPairing(
            lanHost: "mac-a-stale.local", lanPort: 40000)
        try await b.pair(with: payload.qrString())

        #expect(await bStore.all().first?.deviceID == a.identity.hostID)
        #expect(dialer.dialed.first == .bonjour(
            serviceName: "mac-a-live", domain: "local."))

        await b.stop()
        await a.host.stop()
    }

    /// Routed DNS-SD candidates are live-direct routes just like local Bonjour: they precede a
    /// persisted LAN hint, and an ordinary dial failure falls through to that stored hint.
    @Test func wideAreaDiscoveryPrecedesStoredLANAndFallsThrough() async throws {
        let a = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let bIdentity = DeviceIdentity()
        await a.store.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let bStore = InMemoryPairedDeviceStore()
        await bStore.upsert(PairedDevice(
            deviceID: a.identity.hostID, label: "Mac A", staticPublicKey: a.identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "stored.example:41000")))
        let wide = PeerEndpoint.bonjour(serviceName: "wide-a", domain: "corp.example.")
        let stored = PeerEndpoint.lan(host: "stored.example", port: 41000)
        let dialer = ScriptedPeerDialer(failures: [(wide, 1)])
        dialer.route(host: "stored.example", to: a.listener)
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: a.identity.staticPublicKey)
        let discovery = StubPeerDiscovery(byFingerprint: [fingerprint: [wide]])
        let (b, _, _) = makePeerClient(
            dialer: dialer, identity: bIdentity, store: bStore, discovery: discovery)
        _ = await b.start()

        let connected = await poll { (await b.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == a.identity.hostID)
        #expect(Array(dialer.dialed.prefix(2)) == [wide, stored])

        await b.stop()
        await a.host.stop()
    }

    /// Discovery supplies only an untrusted route. Pairing can use that route ahead of Relay, but
    /// the service name/domain never enters `PeerAddresses`; only authenticated Welcome/payload
    /// address assertions are persisted after Noise completes.
    @Test func pairsDirectlyFromWideAreaHitWithoutPersistingItOrDialingRelay() async throws {
        let a = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let wide = PeerEndpoint.bonjour(serviceName: "wide-a", domain: "corp.example.")
        let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "relay-unused")
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "wide-a", to: a.listener)
        dialer.route(host: "relay-unused", to: a.listener)
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: a.identity.staticPublicKey)
        let discovery = StubPeerDiscovery(byFingerprint: [fingerprint: [wide]])
        let (b, _, bStore) = makePeerClient(dialer: dialer, discovery: discovery)
        let payload = await a.host.beginPairing(
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-unused"))

        try await b.pair(with: payload.qrString())

        #expect(dialer.dialed == [wide])
        #expect(!dialer.dialed.contains(relay))
        let pinned = await bStore.all().first
        #expect(pinned?.deviceID == a.identity.hostID)
        #expect(pinned?.addresses?.lanHint == nil)
        #expect(pinned?.addresses?.lanCandidates == nil)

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

    /// The production fan-in bounds a hostile discovery source before `PeerClient` can dial it.
    @Test func discoveryCapLimitsPairingDialsBeforeRelayFallback() async throws {
        let a = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let discovered = (0..<500).map {
            PeerEndpoint.bonjour(
                serviceName: String(format: "host-%03d", $0), domain: "corp.example.")
        }
        let discovery = PeerDiscoveryAggregator(
            sources: [StubPeerDiscovery(endpoints: discovered)])
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "relay-after-cap", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer, discovery: discovery)
        let relay = PeerEndpoint.relay(
            baseURLString: nil, membershipToken: "relay-after-cap")
        let payload = await a.host.beginPairing(
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-after-cap"))

        try await b.pair(with: payload.qrString())

        #expect(dialer.dialed == Array(discovered.prefix(4)) + [relay])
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

    /// Tailnet-only codes remain a complete pairing bootstrap, complementing the LAN-only and
    /// Relay-only pairing regressions in this suite.
    @Test func pairsOverTailnetOnlyCode() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "100.64.0.9", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(
            transport: .tailnet,
            tailnetHost: "100.64.0.9", tailnetPort: SyncTransportSetting.tailnetPort)
        try await b.pair(with: payload.qrString())

        #expect(dialer.dialed.first == .tailnet(
            host: "100.64.0.9", port: SyncTransportSetting.tailnetPort))
        #expect(await bStore.all().first?.addresses?.tailnet == "100.64.0.9")

        await b.stop()
        await a.host.stop()
    }

    /// With every method present, pairing attempts LAN → Tailnet → Relay and falls through each
    /// failed connection without changing the expected Noise host key.
    @Test func pairingFallsBackAcrossAllTransportsInPlannerOrder() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        // The first two candidates intentionally have no route; Relay is the successful fallback.
        dialer.route(host: "relay-all", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(
            lanHost: "mac-a-dead.local", lanPort: 41000,
            tailnetHost: "100.64.0.9", tailnetPort: SyncTransportSetting.tailnetPort,
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-all"))
        try await b.pair(with: payload.qrString())

        #expect(Array(dialer.dialed.prefix(3)) == [
            .lan(host: "mac-a-dead.local", port: 41000),
            .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
            .relay(baseURLString: nil, membershipToken: "relay-all"),
        ])
        #expect(await bStore.all().first?.deviceID == a.identity.hostID)

        await b.stop()
        await a.host.stop()
    }

    /// All additive LAN candidates are consumed. The legacy scalar may mirror the first new entry;
    /// the planner collapses that host/port and tries each remaining LAN address exactly once.
    @Test func pairingTriesMultiplePayloadLANCandidatesOnceInStableOrder() async throws {
        let a = try await HostEnd(bridge: FakeSyncBridge(localAddresses: nil))
        let dialer = ScriptedPeerDialer()
        dialer.route(host: "mac-b.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        let issued = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        let payload = PairingPayload(
            protocolVersion: issued.protocolVersion,
            hostName: issued.hostName,
            hostStaticKey: issued.hostStaticKey,
            pairingSecret: issued.pairingSecret,
            lanHost: "mac-a.local",
            lanPort: 41000,
            lanCandidates: [
                WireLANEndpoint(host: "mac-z.local", port: 43000),
                WireLANEndpoint(host: "mac-a.local", port: 41000),
                WireLANEndpoint(host: "mac-b.local", port: 42000),
            ])

        try await b.pair(with: payload.qrString())

        #expect(dialer.dialed == [
            .lan(host: "mac-z.local", port: 43000),
            .lan(host: "mac-a.local", port: 41000),
            .lan(host: "mac-b.local", port: 42000),
        ])
        #expect(await bStore.all().first?.addresses?.lanCandidates == payload.lanCandidates)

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

    /// A partial Welcome must refine the payload, not erase complementary bootstrap hints.
    @Test func pairingMergesPartialWelcomeWithPayloadAddresses() async throws {
        let welcomeAddresses = PeerAddresses(lanHint: "mac-a-current.local:42000")
        let a = try await HostEnd(bridge: FakeSyncBridge(localAddresses: welcomeAddresses))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a-payload.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(
            lanHost: "mac-a-payload.local", lanPort: 41000,
            lanCandidates: [
                WireLANEndpoint(host: "mac-a-payload.local", port: 41000),
                WireLANEndpoint(host: "mac-a-routed.example", port: 43000),
            ],
            tailnetHost: "100.64.0.11", tailnetPort: SyncTransportSetting.tailnetPort,
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-merge"))
        try await b.pair(with: payload.qrString())

        let addresses = await bStore.all().first?.addresses
        #expect(addresses?.lanHint == "mac-a-current.local:42000")
        #expect(addresses?.lanCandidates == payload.lanCandidates)
        #expect(addresses?.tailnet == "100.64.0.11")
        #expect(addresses?.relayRoomID == a.identity.hostID)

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

    @Test func helloAdvertisesHydrangeaStorage() async throws {
        let advertised = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 805_306_368,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: false)
        let bridge = FakeSyncBridge(
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, _) = makePeerClient(
            dialer: dialer, storageAdvertisement: { advertised })
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())

        let observed = await poll {
            (await a.store.all()).filter {
                $0.deviceID == bIdentity.hostID
                    && $0.wireObservation?.hydrangeaStorage == advertised
            }
        }
        #expect(observed.count == 1)

        await b.stop()
        await a.host.stop()
    }

    @Test func welcomeIngestsHydrangeaStorageIntoPresenceAndPersistence() async throws {
        let advertised = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .all,
            hydrangeaRemainingBudgetBytes: 1_610_612_736,
            hydrangeaAcceptsNewPlacements: false,
            hydrangeaAlwaysOn: true)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                hydrangeaStorage: advertised),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, store) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())

        let present = await poll {
            (await b.presences()).filter { $0.connected && $0.hydrangeaStorage == advertised }
        }
        #expect(present.first?.connected == true)
        let persisted = await poll {
            (await store.all()).filter { $0.wireObservation?.hydrangeaStorage == advertised }
        }
        #expect(persisted.count == 1)

        await b.stop()
        await a.host.stop()
    }

    @Test func liveHydrangeaStorageUpdateChangesOnlyStoragePresenceAndPersists() async throws {
        let initial = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .all,
            hydrangeaRemainingBudgetBytes: 2_147_483_648,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: true)
        let updated = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 536_870_912,
            hydrangeaAcceptsNewPlacements: false,
            hydrangeaAlwaysOn: false)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                hydrangeaStorage: initial),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, store) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll {
            (await b.presences()).filter { $0.connected && $0.hydrangeaStorage == initial }
        }

        await bridge.push(.hydrangeaStorageChanged(updated))
        let present = await poll {
            (await b.presences()).filter { $0.hydrangeaStorage == updated }
        }
        #expect(present.first?.connected == true)
        #expect(present.first?.transport == .lan)
        let persisted = await poll {
            (await store.all()).filter { $0.wireObservation?.hydrangeaStorage == updated }
        }
        #expect(persisted.count == 1)

        await b.stop()
        await a.host.stop()
    }

    /// Regression: a live `hydrangeaStorageChanged` push used to be folded through
    /// `PeerWireObservation.merge` as a storage-only observation, whose non-optional
    /// `lastAdvertised*` flags default to `false`. A peer with a sticky v2-opener / retained-root
    /// attestation therefore flipped to *regressed* (Fleet gate FAIL) a few seconds after its
    /// handshake, without ever advertising anything false. A push carries no capability evidence.
    @Test func liveHydrangeaStoragePushDoesNotRegressStickyFleetGateAttestation() async throws {
        let initial = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .all,
            hydrangeaRemainingBudgetBytes: 2_147_483_648,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: true)
        let updated = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 536_870_912,
            hydrangeaAcceptsNewPlacements: false,
            hydrangeaAlwaysOn: false)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], hydrangeaStorage: initial,
                canOpenSealedV2: true, canRestoreHydrangeaRetainedRootsV1: true),
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, store) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        let attested = await poll {
            (await store.all()).filter {
                $0.wireObservation?.canOpenSealedV2At != nil
                    && $0.wireObservation?.canRestoreHydrangeaRetainedRootsV1At != nil
            }
        }
        #expect(attested.count == 1)
        _ = await poll {
            (await b.presences()).filter { $0.connected && $0.hydrangeaStorage == initial }
        }

        await bridge.push(.hydrangeaStorageChanged(updated))
        let pushed = await poll {
            (await store.all()).filter { $0.wireObservation?.hydrangeaStorage == updated }
        }
        let observation = try #require(pushed.first?.wireObservation)
        #expect(observation.canOpenSealedV2At != nil)
        #expect(observation.lastAdvertisedCanOpenSealedV2)
        #expect(observation.canRestoreHydrangeaRetainedRootsV1At != nil)
        #expect(observation.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1)
        #expect(observation.maxDecodableWireDialect == SyncProtocol.version)

        await b.stop()
        await a.host.stop()
    }

    @Test func offlinePresenceSeedsHydrangeaStorageFromWireObservation() async throws {
        let advertised = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 268_435_456,
            hydrangeaAcceptsNewPlacements: false,
            hydrangeaAlwaysOn: false)
        let identity = DeviceIdentity()
        let peer = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: peer.hostID, label: "Offline Mac",
            staticPublicKey: peer.staticPublicKey, scope: .control,
            pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            wireObservation: PeerWireObservation(
                hydrangeaStorage: advertised, observedAt: Date())))
        let (client, _, _) = makePeerClient(
            dialer: LoopbackPeerDialer(), identity: identity, store: store)
        _ = await client.start()

        let seeded = await poll {
            (await client.presences()).filter { $0.hydrangeaStorage == advertised }
        }
        #expect(seeded.first?.connected == false)

        await client.stop()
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

    @Test func routesAppEventsToThePeerClientHandlerWithoutInterpretation() async throws {
        actor AppSink {
            private(set) var values: [(String, JSONValue, String)] = []
            func record(_ namespace: String, _ body: JSONValue, _ peer: String) {
                values.append((namespace, body, peer))
            }
        }
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canRouteAppMessages: true),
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
        _ = await poll {
            await bridge.appEventSubscriberCount() == 1 ? [true] : []
        }

        let body = JSONValue.object([
            "future": .array([.string("opaque"), .number(9)])
        ])
        await bridge.pushAppEvent(
            SyncAppMessage(namespace: "com.example.fixture", body: body),
            to: bIdentity.hostID)
        let received = await poll { await sink.values }
        #expect(received.first?.0 == "com.example.fixture")
        #expect(received.first?.1 == body)
        #expect(received.first?.2 == a.identity.hostID)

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

    @Test func cancelledHydrangeaHeadFetchDropsItsSinkAndIgnoresLateReply() async throws {
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true))
        let host = try await HostEnd(bridge: bridge)
        let dialer = BufferedOutboundDialer()
        dialer.route(host: "mac-a.local", to: host.listener)
        let (client, _, _) = makePeerClient(dialer: dialer)
        _ = await client.start()
        try await client.pair(with: (await host.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await client.presences()).filter(\.connected) }
        let channel = try #require(dialer.lastChannel)
        channel.pause()

        let fetch = Task {
            await client.fetchHydrangeaHeads(projectUUID: UUID(), from: host.identity.hostID)
        }
        for _ in 0..<200 where channel.bufferedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(channel.bufferedCount > 0)
        fetch.cancel()
        #expect(await fetch.value == nil)

        channel.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await client.fetchHydrangeaHeads(
            projectUUID: UUID(), from: host.identity.hostID) == [])
        await client.stop()
        await host.host.stop()
    }

    @Test func cancelledHydrangeaBlobFetchReturnsPartialAndIgnoresLateReply() async throws {
        let projectUUID = UUID()
        let id = String(repeating: "ab", count: 32)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true))
        let host = try await HostEnd(bridge: bridge)
        let dialer = BufferedOutboundDialer()
        dialer.route(host: "mac-a.local", to: host.listener)
        let (client, _, _) = makePeerClient(dialer: dialer)
        _ = await client.start()
        try await client.pair(with: (await host.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await client.presences()).filter(\.connected) }
        let channel = try #require(dialer.lastChannel)
        channel.pause()

        let fetch = Task {
            await client.fetchHydrangeaManifests(
                ids: [id], projectUUID: projectUUID, from: host.identity.hostID)
        }
        for _ in 0..<200 where channel.bufferedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(channel.bufferedCount > 0)
        fetch.cancel()
        #expect(await fetch.value == [:])

        channel.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await client.fetchHydrangeaManifests(
            ids: [id], projectUUID: projectUUID, from: host.identity.hostID) == [:])
        await client.stop()
        await host.host.stop()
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
        func summary(
            _ id: String, status: SessionStatus = .running,
            appFacets: [String: JSONValue]? = nil
        ) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
                backend: .claudeCode, status: status, title: "chat-\(id)", branch: "nucleic/\(id)",
                lastSeq: 5, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                appFacets: appFacets)
        }
        let peerFacets = ["com.example.host": JSONValue.object(["tier": .string("pro")])]
        let sessionFacets = ["com.example.session": JSONValue.object(["color": .string("blue")])]
        let bridge = FakeSyncBridge(
            hostInfo: HostInfo(
                hostID: "host", hostName: "Andrew's Mac", appFacets: peerFacets),
            sessions: [summary("s1", appFacets: sessionFacets), summary("s2")],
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
        #expect(synced.first?.appFacets == peerFacets)
        #expect(synced.first?.sessions.first { $0.sessionID.rawValue == "s1" }?.appFacets
            == sessionFacets)
        var changedFacets = try #require(synced.first)
        changedFacets.appFacets = ["com.example.host": .object(["tier": .string("team")])]
        #expect(changedFacets != synced.first)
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

    /// Canary 1041: the welcome marks a peer connected before its `.sessionList` lands, and the
    /// empty rows in between read as "the peer dropped every session". `sessionListReceived` says
    /// which: false from the welcome until the list is applied, true after a list that really
    /// arrived even when it is empty, and false again once the connection drops.
    @Test func sessionListReceivedIsFalseFromTheWelcomeUntilTheListAndAfterADisconnect()
        async throws
    {
        actor History {
            private(set) var snapshots: [PeerClient.PeerPresence] = []
            func append(_ batch: [PeerClient.PeerPresence]) { snapshots += batch }
        }
        let bridge = FakeSyncBridge(
            sessions: [], localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        let history = History()
        let stream = await b.start()
        let recorder = Task { for await batch in stream { await history.append(batch) } }
        try await b.pair(with: (await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())

        // The empty list that was really sent is marked received.
        let listed = await poll {
            (await history.snapshots).filter { $0.connected && $0.sessionListReceived }
        }
        #expect(listed.first?.sessions.isEmpty == true)
        // Every connected snapshot before it was published with the flag down.
        let snapshots = await history.snapshots
        let firstListed = try #require(
            snapshots.firstIndex { $0.connected && $0.sessionListReceived })
        let welcomed = snapshots[..<firstListed].filter(\.connected)
        #expect(!welcomed.isEmpty)
        #expect(welcomed.allSatisfy { !$0.sessionListReceived })

        // A drop lowers it again, held rows or not.
        dialer.lastChannel?.close()
        let dropped = await poll {
            (await history.snapshots)[firstListed...].filter { !$0.connected }
        }
        #expect(!dropped.isEmpty)
        #expect(dropped.allSatisfy { !$0.sessionListReceived })

        recorder.cancel()
        await b.stop()
        await a.host.stop()
    }

    @Test func treeApprovalUpsertsEveryMatchingPeerSubscriptionExactlyOnce() async throws {
        actor SubscriptionSink {
            private(set) var snapshots: Set<String> = []
            private(set) var approvals: [String: [ApprovalID]] = [:]

            func consume(
                _ stream: AsyncStream<PeerClient.RemoteSessionUpdate>,
                bucket: String
            ) {
                Task {
                    for await update in stream {
                        switch update {
                        case .snapshot:
                            snapshots.insert(bucket)
                        case .approvalRequested(let request):
                            approvals[bucket, default: []].append(request.id)
                        default:
                            break
                        }
                    }
                }
            }
        }

        let supervisor = SessionID(rawValue: "supervisor")
        let worker = SessionID(rawValue: "worker")
        func summary(
            _ id: SessionID, parent: SessionID? = nil, root: SessionID? = nil
        ) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: id, projectID: "p1", projectName: "ProjA",
                backend: .claudeCode, status: .awaitingApproval,
                title: id.rawValue, branch: "branch", lastSeq: 1, diffStat: nil,
                updatedAt: Date(timeIntervalSince1970: 1),
                workerParentSessionID: parent, workerRootSessionID: root)
        }
        let supervisorSummary = summary(supervisor)
        let workerSummary = summary(worker, parent: supervisor, root: supervisor)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canServeTreeApprovals: true),
            sessions: [supervisorSummary, workerSummary],
            snapshots: [
                supervisor: SessionSnapshot(
                    summary: supervisorSummary, recentEvents: [],
                    pendingApprovals: [], cursor: 1),
                worker: SessionSnapshot(
                    summary: workerSummary, recentEvents: [],
                    pendingApprovals: [], cursor: 1),
            ],
            localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, _, _) = makePeerClient(dialer: dialer)
        _ = await b.start()
        try await b.pair(with: (await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000)).qrString())
        _ = await poll { (await b.presences()).filter(\.connected) }

        let sink = SubscriptionSink()
        let supervisorStream = await b.openRemoteSession(supervisor, on: a.identity.hostID)
        let workerStream = await b.openRemoteSession(worker, on: a.identity.hostID)
        await sink.consume(supervisorStream, bucket: "supervisor")
        await sink.consume(workerStream, bucket: "worker")
        _ = await poll { await sink.snapshots.count == 2 ? [true] : [] }

        let approval = ApprovalRequest(
            id: ApprovalID(rawValue: "tree-live"), sessionID: worker,
            toolCallID: nil, toolName: "Write", input: .object([:]),
            title: "Tree approval", risk: .write,
            createdAt: Date(timeIntervalSince1970: 2))
        await bridge.push(.approvalRequested(approval))
        _ = await poll {
            await sink.approvals.values.reduce(0) { $0 + $1.count } == 2 ? [true] : []
        }
        #expect(await sink.approvals["supervisor"] == [approval.id])
        #expect(await sink.approvals["worker"] == [approval.id])

        await b.closeRemoteSession()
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

    /// The accepting Mac's authenticated decline is ceremony-terminal: alternate transports are
    /// not tried (and therefore cannot prompt the host again).
    @Test func hostDeclineSurfacesAsPairError() async throws {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        await bridge.setApproveMacPairing(false)
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: a.listener)
        dialer.route(host: "100.64.0.9", to: a.listener)
        dialer.route(host: "relay-decline", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(
            lanHost: "mac-a.local", lanPort: 41000,
            tailnetHost: "100.64.0.9", tailnetPort: SyncTransportSetting.tailnetPort,
            relay: WireRelayMembership(roomID: a.identity.hostID, token: "relay-decline"))
        await #expect(throws: PeerPairError.declined("pairing declined on the host")) {
            try await b.pair(with: payload.qrString())
        }
        #expect(await bStore.all().isEmpty)
        #expect(await a.store.all().isEmpty)
        #expect(dialer.dialed == [.lan(host: "mac-a.local", port: 41000)])

        await b.stop()
        await a.host.stop()
    }

    /// If a multihomed candidate drops while its authenticated request is still awaiting the
    /// host's decision, the next path receives pairing-busy. That is retryable across candidates
    /// and must never be rewritten as a user decline while the original dialog is still visible.
    @Test func droppedCandidateWhileHostIsDecidingSurfacesBusyNotDeclined() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        await bridge.suspendNextMacPairingApprovalRequest()
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a-en0.local", to: a.listener)
        dialer.route(host: "mac-a-en1.local", to: a.listener)
        let (b, _, bStore) = makePeerClient(dialer: dialer)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanCandidates: [
            WireLANEndpoint(host: "mac-a-en0.local", port: 41000),
            WireLANEndpoint(host: "mac-a-en1.local", port: 42000),
        ])
        let pairing = Task { try await b.pair(with: payload.qrString()) }
        let firstRequest = await poll { await bridge.macPairingRequests }
        #expect(firstRequest.count == 1)

        dialer.lastChannel?.close()
        await #expect(throws: PeerPairError.hostStillDeciding) {
            try await pairing.value
        }
        #expect(dialer.dialed == [
            .lan(host: "mac-a-en0.local", port: 41000),
            .lan(host: "mac-a-en1.local", port: 42000),
        ])
        #expect(await bridge.macPairingRequests.count == 2)
        #expect(await bStore.all().isEmpty)

        await bridge.resolvePendingMacPairingApproval(.declined)
        await b.stop()
        await a.host.stop()
    }

    /// Per-candidate bounds do not accumulate beyond the accepting node's fixed approval window.
    /// A short injected whole-ceremony bound cancels the suspended first path before candidate two.
    @Test func pairingCeremonyDeadlinePreventsLateCandidateDial() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        await bridge.suspendNextMacPairingApprovalRequest()
        let a = try await HostEnd(bridge: bridge)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a-en0.local", to: a.listener)
        dialer.route(host: "mac-a-en1.local", to: a.listener)
        let planner = PeerConnectionCandidatePlanner(deadlines: .init(
            connect: .seconds(1),
            pairHandshake: .seconds(5),
            reconnectHandshake: .seconds(1),
            pairCeremony: .seconds(1)))
        let (b, _, _) = makePeerClient(dialer: dialer, candidatePlanner: planner)

        let payload = await a.host.beginPairing(lanCandidates: [
            WireLANEndpoint(host: "mac-a-en0.local", port: 41000),
            WireLANEndpoint(host: "mac-a-en1.local", port: 42000),
        ])
        let pairing = Task { try await b.pair(with: payload.qrString()) }
        _ = await poll { await bridge.macPairingRequests }

        await #expect(throws: PeerPairError.pairingWindowExpired) {
            try await pairing.value
        }
        #expect(dialer.dialed == [.lan(host: "mac-a-en0.local", port: 41000)])

        await bridge.resolvePendingMacPairingApproval(.declined)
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

    /// The `v2Emit` kill switch (runbook §5.2): a real host with the switch explicitly off refuses
    /// the v2 preamble itself, and a v2-dialing client lands on v1 on both legs — the same
    /// stage-based redial a pre-negotiation host triggers.
    @Test func aV2DialerLandsOnV1AgainstASwitchDownHost() async throws {
        let hostAddresses = PeerAddresses(lanHint: "mac-a.local:41000")
        let bridge = FakeSyncBridge(localAddresses: hostAddresses)
        let a = try await HostEnd(bridge: bridge, refusesV2Offers: true)
        // Admits both dialects, so every refusal below is the host's own.
        let dialer = LegacyOnlyPeerDialer(
            admits: [SyncProtocol.legacyVersion, SyncProtocol.version])
        dialer.route(host: "mac-a.local", to: a.listener)
        let (b, bIdentity, bStore) = makePeerClient(
            dialer: dialer, outboundProtocolVersion: SyncProtocol.version)
        _ = await b.start()

        let payload = await a.host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)
        try await b.pair(with: payload.qrString())
        #expect(await bStore.all().first?.deviceID == a.identity.hostID)
        #expect(await a.store.all().first?.deviceID == bIdentity.hostID)

        let connected = await poll { (await b.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == a.identity.hostID)

        let offered = dialer.offeredVersions
        #expect(offered.prefix(2) == [SyncProtocol.version, SyncProtocol.legacyVersion])
        #expect(offered.filter { $0 == SyncProtocol.legacyVersion }.count >= 2)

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
        let plural = PeerClient.endpoints(for: PeerAddresses(
            lanHint: "10.0.0.4:51000",
            lanCandidates: [
                WireLANEndpoint(host: "10.0.0.8", port: 52000),
                WireLANEndpoint(host: "10.0.0.4", port: 51000),
            ],
            tailnet: "100.64.0.9"))
        #expect(plural == [
            .lan(host: "10.0.0.8", port: 52000),
            .lan(host: "10.0.0.4", port: 51000),
            .lan(host: "10.0.0.4", port: 51000),
            .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
        ])
        #expect(PeerClient.endpoints(for: nil).isEmpty)
        #expect(PeerClient.endpoints(for: PeerAddresses()).isEmpty)
        #expect(PeerClient.endpoints(for: PeerAddresses(lanHint: "no-port")).isEmpty)
    }

    @Test func pairingEndpointDerivationIsDirectFirst() {
        let payload = PairingPayload(
            hostName: "Mac A", hostStaticKey: Data(repeating: 1, count: 32),
            pairingSecret: Data(repeating: 2, count: 32),
            lanHost: "10.0.0.4", lanPort: 51000,
            lanCandidates: [
                WireLANEndpoint(host: "10.0.0.8", port: 52000),
                WireLANEndpoint(host: "10.0.0.4", port: 51000),
            ],
            tailnetHost: "100.64.0.9", tailnetPort: SyncTransportSetting.tailnetPort,
            relayMembershipToken: "relay-token")
        #expect(PeerClient.endpoints(fromPayload: payload) == [
            .lan(host: "10.0.0.8", port: 52000),
            .lan(host: "10.0.0.4", port: 51000),
            .lan(host: "10.0.0.4", port: 51000),
            .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
            .relay(baseURLString: nil, membershipToken: "relay-token"),
        ])
        #expect(PeerConnectionCandidatePlanner().candidates(
            explicitOrPersisted: PeerClient.endpoints(fromPayload: payload),
            purpose: .pair) == [
                .lan(host: "10.0.0.8", port: 52000),
                .lan(host: "10.0.0.4", port: 51000),
                .tailnet(host: "100.64.0.9", port: SyncTransportSetting.tailnetPort),
                .relay(baseURLString: nil, membershipToken: "relay-token"),
            ])
    }

    @Test func candidatePlannerCoversTransportMatrixAndDeduplicates() {
        let planner = PeerConnectionCandidatePlanner()
        let lan = PeerEndpoint.lan(host: "mac-a.local", port: 41000)
        let tailnet = PeerEndpoint.tailnet(
            host: "100.64.0.9", port: SyncTransportSetting.tailnetPort)
        let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "relay-token")

        for endpoint in [lan, tailnet, relay] {
            #expect(planner.candidates(
                explicitOrPersisted: [endpoint], purpose: .pair) == [endpoint])
        }
        let shuffled = [relay, tailnet, lan]
        let requiredOrder = [lan, tailnet, relay]
        #expect(planner.candidates(
            explicitOrPersisted: shuffled, purpose: .pair) == requiredOrder)
        #expect(planner.candidates(
            explicitOrPersisted: shuffled, purpose: .reconnect) == requiredOrder)

        let interfacePreferred = [
            PeerEndpoint.lan(host: "192.168.1.5", port: 41000),
            PeerEndpoint.lan(host: "10.211.55.2", port: 41000),
        ]
        #expect(planner.candidates(
            explicitOrPersisted: interfacePreferred,
            purpose: .pair) == interfacePreferred)

        let liveSocket = PeerEndpoint.lan(host: "MAC-A.LOCAL.", port: 41000)
        let bonjour = PeerEndpoint.bonjour(serviceName: "Mac A", domain: "local.")
        let persistedOther = PeerEndpoint.lan(host: "mac-b.local", port: 42000)
        #expect(planner.candidates(
            explicitOrPersisted: [lan, persistedOther, tailnet, relay, lan],
            liveDiscovered: [liveSocket, bonjour, liveSocket],
            purpose: .reconnect) == [
                bonjour,
                liveSocket,       // wins the normalized host/port duplicate over persisted LAN
                persistedOther,
                tailnet,
                relay,
            ])
    }
}

// MARK: - Dial failures (atlas 2026-10-28: "Connection refused" was discarded by `try?`)

/// Collects the dial log lines `PeerClient` writes.
private final class DialLogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}

/// Every dial throws the same error.
private struct FailingPeerDialer: PeerDialer {
    let error: any Error
    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel { throw error }
}

/// Fails the first dials of one endpoint, then routes to a listener.
private final class FlakyPeerDialer: PeerDialer, @unchecked Sendable {
    private let inner = LoopbackPeerDialer()
    private let lock = NSLock()
    private var remaining: Int
    init(failing count: Int) { remaining = count }
    func route(host: String, to listener: ManualListener) { inner.route(host: host, to: listener) }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let fail = lock.withLock { () -> Bool in
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if fail {
            throw PeerDialError.unreachable(
                "posix(POSIXErrorCode(rawValue: \(ECONNREFUSED)): Connection refused)")
        }
        return try await inner.dial(endpoint)
    }
}

@Suite struct PeerClientDialFailureTests {
    private func makeClient(
        dialer: any PeerDialer, identity: DeviceIdentity = DeviceIdentity(),
        store: any PairedDeviceStore
    ) -> PeerClient {
        PeerClient(
            identity: identity, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Mac B",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50)))
    }

    private func pairedStore(
        hostIdentity: DeviceIdentity, addresses: PeerAddresses?
    ) async -> InMemoryPairedDeviceStore {
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: hostIdentity.hostID, label: "Mac A",
            staticPublicKey: hostIdentity.staticPublicKey, scope: .control, pairedAt: Date(),
            kind: .mac, capabilities: .hostAndAgents, addresses: addresses))
        return store
    }

    @Test func classifiesARefusedConnectionByErrnoAndByText() {
        let byErrno = PeerDialFailure.classify(
            NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)))
        #expect(byErrno.reason == .refused)
        #expect(byErrno.errnoCode == ECONNREFUSED)
        #expect(byErrno.errorDomain == NSPOSIXErrorDomain)

        // The production dialers wrap the transport error's description.
        let wrapped = PeerDialFailure.classify(PeerDialError.unreachable(
            "posix(POSIXErrorCode(rawValue: \(ECONNREFUSED)): Connection refused)"))
        #expect(wrapped.reason == .refused)
        #expect(wrapped.errnoCode == ECONNREFUSED)

        let textOnly = PeerDialFailure.classify(PeerDialError.unreachable("connection refused"))
        #expect(textOnly.reason == .refused)
        #expect(textOnly.errnoCode == nil)

        #expect(PeerDialFailure.classify(PeerDialError.timedOut).reason == .timedOut)
        #expect(PeerDialFailure.classify(PeerDialError.unreachable("No route to host")).reason
            == .unreachable)
        #expect(PeerDialFailure.classify(PeerDialError.unreachable("scripted")).reason == .other)
    }

    @Test func anEndpointDescriptionNeverCarriesTheRelayToken() {
        let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "s3cret-token")
        #expect(relay.dialDescription == "relay")
        #expect(PeerEndpoint.lan(host: "192.168.1.5", port: 43763).dialDescription
            == "lan 192.168.1.5:43763")
    }

    @Test func theDialLogLimiterAllowsFivePerMinuteAndReportsTheSuppressedCount() {
        var limiter = PeerDialLogLimiter()
        let t0 = ContinuousClock.now
        for second in 0..<5 {
            #expect(limiter.admit(at: t0.advanced(by: .seconds(second))) == 0)
        }
        for second in 5..<8 {
            #expect(limiter.admit(at: t0.advanced(by: .seconds(second))) == nil)
        }
        #expect(limiter.suppressed == 3)
        // The window lapses 60 s after its first line; the next line says what was skipped.
        #expect(limiter.admit(at: t0.advanced(by: .seconds(60))) == 3)
        #expect(limiter.suppressed == 0)
        #expect(limiter.admit(at: t0.advanced(by: .seconds(61))) == 0)
    }

    @Test func aRefusedPeerPublishesItsLastDialErrorAndLogsAtMostFivePerWindow() async throws {
        let host = DeviceIdentity()
        let store = await pairedStore(
            hostIdentity: host, addresses: PeerAddresses(lanHint: "192.168.1.5:43763"))
        let refusal = PeerDialError.unreachable(
            "posix(POSIXErrorCode(rawValue: \(ECONNREFUSED)): Connection refused)")
        let b = makeClient(dialer: FailingPeerDialer(error: refusal), store: store)
        let log = DialLogBox()
        await b.setDialLog { log.append($0) }
        _ = await b.start()

        let failures = await poll(timeout: .seconds(10)) {
            (await b.presences()).compactMap(\.dialFailure).filter { $0.attempts >= 9 }
        }
        let failure = try #require(failures.first)
        #expect(failure.reason == .refused)
        #expect(failure.endpoint == "lan 192.168.1.5:43763")
        #expect(failure.errnoCode == ECONNREFUSED)
        let presence = try #require(await b.presences().first { $0.deviceID == host.hostID })
        #expect(!presence.connected)

        // Nine-plus attempts, five lines: the rest are counted, not written.
        let lines = log.lines
        #expect(lines.count == 5)
        #expect(lines[0].contains("dial failed via lan 192.168.1.5:43763: connection refused"))
        #expect(lines[0].contains("errno \(ECONNREFUSED)"))
        #expect(lines[0].contains("[attempt 1]"))

        // The published failure is the run's identity: a later attempt is not a different value.
        let later = try #require(await b.presences().compactMap(\.dialFailure).first)
        #expect(later == failure)
        #expect(later.firstFailureAt == failure.firstFailureAt)
        await b.stop()
    }

    @Test func aPeerWithNoKnownAddressPublishesNoAddress() async throws {
        let store = await pairedStore(hostIdentity: DeviceIdentity(), addresses: nil)
        let b = makeClient(dialer: FailingPeerDialer(error: PeerDialError.timedOut), store: store)
        let log = DialLogBox()
        await b.setDialLog { log.append($0) }
        _ = await b.start()

        let failures = await poll { (await b.presences()).compactMap(\.dialFailure) }
        #expect(failures.first?.reason == .noAddress)
        #expect(failures.first?.endpoint == nil)
        #expect(log.lines.first?.contains("no address") == true)
        await b.stop()
    }

    @Test func aPeerThatComesBackLogsOneReconnectLineAndClearsTheFailure() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let hostIdentity = DeviceIdentity()
        let hostStore = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: hostStore, dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)
        let bIdentity = DeviceIdentity()
        await hostStore.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let bStore = await pairedStore(
            hostIdentity: hostIdentity, addresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let dialer = FlakyPeerDialer(failing: 3)
        dialer.route(host: "mac-a.local", to: listener)
        let b = makeClient(dialer: dialer, identity: bIdentity, store: bStore)
        let log = DialLogBox()
        await b.setDialLog { log.append($0) }
        _ = await b.start()

        let connected = await poll(timeout: .seconds(10)) { (await b.presences()).filter(\.connected) }
        #expect(connected.first?.deviceID == hostIdentity.hostID)
        #expect(connected.first?.dialFailure == nil)
        let lines = log.lines
        try #require(lines.count >= 4)
        #expect(lines.prefix(3).allSatisfy { $0.contains("dial failed via lan mac-a.local:41000") })
        #expect(lines[3].contains("reconnected after 3 attempts"))
        await b.stop()
        await host.stop()
    }

    // MARK: Redial damping (Canary 1025)

    /// A host that closes every connection seconds after its welcome must not be redialed every
    /// 1.5 s: the short session counts as a failure, so the delay climbs.
    @Test func aSessionClosedFiveSecondsAfterItsWelcomeCountsAsAFailure() {
        #expect(PeerRedialDamping.consecutiveFailures(after: 0, sessionLived: .seconds(5)) == 1)
        #expect(PeerRedialDamping.consecutiveFailures(after: 1, sessionLived: .seconds(5)) == 2)
        #expect(PeerRedialDamping.consecutiveFailures(after: 2, sessionLived: .seconds(29)) == 3)
        // No session at all is a failure, as before.
        #expect(PeerRedialDamping.consecutiveFailures(after: 3, sessionLived: nil) == 4)
        #expect(PeerRedialDamping.isShortSession(.seconds(5)))
        #expect(!PeerRedialDamping.isShortSession(nil))
    }

    @Test func aSessionThatLastsSixtySecondsResetsTheBackoff() {
        #expect(PeerRedialDamping.consecutiveFailures(after: 7, sessionLived: .seconds(60)) == 0)
        #expect(PeerRedialDamping.consecutiveFailures(after: 7, sessionLived: .seconds(30)) == 0)
        #expect(!PeerRedialDamping.isShortSession(.seconds(60)))
    }

    @Test func theDampedDelayDoublesAndIsCapped() {
        let cap = Duration.seconds(30)
        #expect(PeerRedialDamping.delay(consecutiveFailures: 0, cap: cap) == .seconds(1.5))
        #expect(PeerRedialDamping.delay(consecutiveFailures: 1, cap: cap) == .seconds(1.5))
        #expect(PeerRedialDamping.delay(consecutiveFailures: 2, cap: cap) == .seconds(3))
        #expect(PeerRedialDamping.delay(consecutiveFailures: 3, cap: cap) == .seconds(6))
        #expect(PeerRedialDamping.delay(consecutiveFailures: 40, cap: cap) == cap)
        // The 1025 loop: five sessions of ~5 s each now wait 1.5, 3, 6, 12, 24 s, not 1.5 s each.
        var failures = 0
        var delays: [Duration] = []
        for _ in 0..<5 {
            failures = PeerRedialDamping.consecutiveFailures(
                after: failures, sessionLived: .seconds(5))
            delays.append(PeerRedialDamping.delay(consecutiveFailures: failures, cap: cap))
        }
        #expect(delays == [.seconds(1.5), .seconds(3), .seconds(6), .seconds(12), .seconds(24)])
    }

    /// The damping is logged once per run of short sessions, in `mesh-dial`, not once per redial.
    @Test func shortSessionsLogTheDampingOnce() async throws {
        let bridge = FakeSyncBridge(localAddresses: nil)
        let hostIdentity = DeviceIdentity()
        let hostStore = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: hostStore, dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)
        let bIdentity = DeviceIdentity()
        await hostStore.upsert(PairedDevice(
            deviceID: bIdentity.hostID, label: "Mac B", staticPublicKey: bIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let bStore = await pairedStore(
            hostIdentity: hostIdentity, addresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let b = makeClient(dialer: dialer, identity: bIdentity, store: bStore)
        let log = DialLogBox()
        await b.setDialLog { log.append($0) }
        _ = await b.start()

        let first = await poll(timeout: .seconds(5)) { (await b.presences()).filter(\.connected) }
        #expect(!first.isEmpty)
        // Three sessions, each severed at once: the cap (50 ms here) keeps the redials quick.
        for _ in 0..<3 {
            let dialsBefore = dialer.dialed.count
            dialer.lastChannel?.close()
            let back = await poll(timeout: .seconds(5)) {
                (await b.presences()).filter { $0.connected && dialer.dialed.count > dialsBefore }
            }
            #expect(!back.isEmpty)
        }

        let damping = log.lines.filter { $0.contains("counting short sessions as failed dials") }
        #expect(damping.count == 1)
        #expect(damping.first?.contains("after its welcome, under 30 s") == true)
        await b.stop()
        await host.stop()
    }

    /// A peer that cannot be reached, behind a long backoff cap: dials at 0 s, then 1.5 s, then
    /// waits 3 s. Returns once the loop is in that wait.
    private func backedOffClient() async -> (PeerClient, LoopbackPeerDialer) {
        let hostIdentity = DeviceIdentity()
        let store = await pairedStore(
            hostIdentity: hostIdentity, addresses: PeerAddresses(lanHint: "unrouted.local:41000"))
        let dialer = LoopbackPeerDialer()  // no route: every dial fails
        let client = PeerClient(
            identity: DeviceIdentity(), store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: "mac-b", deviceLabel: "Mac B",
                maxReconnectDelay: .seconds(60), idleRecheckDelay: .milliseconds(50)))
        _ = await client.start()
        let two = await poll(timeout: .seconds(5)) { dialer.dialed.count >= 2 ? [true] : [] }
        #expect(two == [true])
        // Barrier: the loop has counted the second failure and is in its 3 s sleep.
        let sleeping = await poll { await client.redialBackoffSleeping }
        #expect(sleeping.count == 1)
        #expect(dialer.dialed.count == 2)
        return (client, dialer)
    }

    /// Asserts the next dial comes well inside `within` (each wait here would otherwise be at
    /// least 3 s), then the one after it inside one 1.5 s step (it would otherwise be 4.5 s).
    private func expectRedialsStartedOver(_ dialer: LoopbackPeerDialer) async {
        let before = dialer.dialed.count
        let started = ContinuousClock.now
        let next = await poll(timeout: .seconds(2)) { dialer.dialed.count > before ? [true] : [] }
        #expect(next == [true])
        #expect(started.duration(to: .now) < .seconds(2))
        let reset = ContinuousClock.now
        let after = await poll(timeout: .seconds(4)) {
            dialer.dialed.count > before + 1 ? [true] : []
        }
        #expect(after == [true])
        #expect(reset.duration(to: .now) < .seconds(3))
    }

    /// A network change ends the backoff sleep at once and starts the failure count over: what
    /// failed on the old path says nothing about the new one.
    @Test func aNetworkPathChangeWakesTheBackoffAndResetsTheCount() async throws {
        let (client, dialer) = await backedOffClient()
        await client.networkPathChanged()
        await expectRedialsStartedOver(dialer)
        await client.stop()
    }

    @Test func aWakeWakesTheBackoffAndResetsTheCount() async throws {
        let (client, dialer) = await backedOffClient()
        await client.refreshAfterWake(reconnectStaleTransports: false)
        await expectRedialsStartedOver(dialer)
        await client.stop()
    }
}
