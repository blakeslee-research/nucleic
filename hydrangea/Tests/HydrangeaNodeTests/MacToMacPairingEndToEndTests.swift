import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer

@testable import HydrangeaNode

@Suite("Mac-to-Mac pairing end to end", .serialized)
struct MacToMacPairingEndToEndTests {
    @Test("Pairing QR keeps only the four preferred LAN candidates")
    func pairingQRCapsLANCandidates() async throws {
        let hosts = (1...12).map { "10.0.0.\($0)" }
        try await withFixture(acceptingLANHosts: hosts) { fixture in
            let window = try await fixture.acceptingNode.openPairingWindow()
            let payload = try PairingPayload(qrString: window.qrString)
            let expected = hosts.prefix(4).map {
                WireLANEndpoint(host: $0, port: fixture.accepting.port)
            }

            #expect(payload.lanCandidates == expected)
            #expect(payload.lanHost == hosts[0])
            #expect(payload.lanPort == fixture.accepting.port)
        }
    }

    @Test("Join completes XXpsk0, bilateral pinning, IK reconnect, roster, and presence")
    func completeNodeCeremony() async throws {
        try await withFixture(seedRosterPeer: true) { fixture in
            let window = try await fixture.acceptingNode.openPairingWindow()
            let payload = try PairingPayload(qrString: window.qrString)
            #expect(payload.hostStaticKey == fixture.accepting.identity.staticPublicKey)
            #expect(payload.pairingSecret.count == 32)
            #expect(payload.lanCandidates?.isEmpty == false)
            #expect(payload.lanPort == fixture.accepting.port)

            let join = Task {
                try await fixture.joiningNode.joinMesh(with: window.qrString)
            }
            let request = try await fixture.acceptingRequest()
            #expect(request.deviceID == fixture.joining.identity.hostID)
            #expect(request.staticPublicKey == fixture.joining.identity.staticPublicKey)

            // Standalone hydrangea intentionally has no AppStore/UI projection. This is the one
            // fidelity difference from the monorepo twin: answer the correlated node DTO directly.
            await fixture.acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(
                    requestID: request.requestID,
                    approved: true))

            let welcome = try await join.value
            #expect(welcome.deviceID == fixture.accepting.identity.hostID)
            #expect(welcome.grantedScope == .control)

            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                let rows = await fixture.accepting.store.all()
                return rows.contains {
                    $0.deviceID == fixture.joining.identity.hostID
                        && $0.staticPublicKey == fixture.joining.identity.staticPublicKey
                }
            })
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                let rows = await fixture.joining.store.all()
                return rows.contains {
                    $0.deviceID == fixture.accepting.identity.hostID
                        && $0.staticPublicKey == fixture.accepting.identity.staticPublicKey
                } && rows.contains { $0.deviceID == fixture.rosterPeerID }
            })

            let acceptingProjection = await fixture.acceptingNode.pairedDevices()
            let joiningProjection = await fixture.joiningNode.pairedDevices()
            #expect(Set(acceptingProjection.map(\.deviceID)).isSuperset(of: [
                fixture.joining.identity.hostID, fixture.rosterPeerID,
            ]))
            #expect(Set(joiningProjection.map(\.deviceID)).isSuperset(of: [
                fixture.accepting.identity.hostID, fixture.rosterPeerID,
            ]))

            // `pair` disconnected its temporary XXpsk0 client before returning. The second dial is
            // therefore the managed pinned-key IK connection; both node snapshots receive presence.
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                let peers = await fixture.joiningNode.diagnostics.peers
                return fixture.joining.dialer.dialed.count >= 2
                    && peers.contains {
                        $0.deviceID == fixture.accepting.identity.hostID && $0.connected
                    }
            })
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await fixture.acceptingNode.diagnostics.peers.contains {
                    $0.deviceID == fixture.joining.identity.hostID && $0.connected
                }
            })
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await fixture.joiningNode.diagnostics.peers.contains {
                    $0.deviceID == fixture.rosterPeerID
                }
            })
        }
    }

    @Test("Decline is terminal and pins neither node")
    func declinePinsNothing() async throws {
        try await withFixture { fixture in
            let window = try await fixture.acceptingNode.openPairingWindow()
            let join = Task {
                try await fixture.joiningNode.joinMesh(with: window.qrString)
            }
            let request = try await fixture.acceptingRequest()
            await fixture.acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(
                    requestID: request.requestID,
                    approved: false))

            await expectPairingFailure(join)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
            #expect(await fixture.acceptingDelegate.closures() == [
                NodeTestHostDelegate.Closure(
                    requestID: request.requestID,
                    reason: .declined),
            ])
        }
    }

    @Test("A stale request ID cannot settle the current pairing")
    func staleRequestIDIsANoOp() async throws {
        try await withFixture { fixture in
            let window = try await fixture.acceptingNode.openPairingWindow()
            let join = Task {
                try await fixture.joiningNode.joinMesh(with: window.qrString)
            }
            let request = try await fixture.acceptingRequest()

            await fixture.acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(
                    requestID: UUID(),
                    approved: true))
            #expect(await fixture.acceptingNode.pendingInboundPairing?.request == request)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)

            await fixture.acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(
                    requestID: request.requestID,
                    approved: false))
            await expectPairingFailure(join)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
        }
    }

    @Test("Approval after the node timeout fails closed")
    func approvalAfterTimeoutPinsNothing() async throws {
        let clock = NodeTestClockProbe()
        try await withFixture(acceptingClock: clock) { fixture in
            let window = try await fixture.acceptingNode.openPairingWindow()
            let join = Task {
                try await fixture.joiningNode.joinMesh(with: window.qrString)
            }
            let request = try await fixture.acceptingRequest()

            await clock.waitUntilSleeping(duration: .seconds(120))
            await clock.releaseOne(duration: .seconds(120))
            await expectPairingFailure(join)
            #expect(await fixture.acceptingDelegate.closures() == [
                NodeTestHostDelegate.Closure(
                    requestID: request.requestID,
                    reason: .timedOut),
            ])

            await fixture.acceptingNode.respondToInboundPairing(
                HydrangeaInboundPairingResponse(
                    requestID: request.requestID,
                    approved: true))
            #expect(await fixture.acceptingNode.pendingInboundPairing == nil)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
        }
    }

    private func withFixture(
        seedRosterPeer: Bool = false,
        acceptingClock: NodeTestClockProbe? = nil,
        acceptingLANHosts: [String]? = nil,
        body: (PairingEndToEndNodeFixture) async throws -> Void
    ) async throws {
        let fixture = await PairingEndToEndNodeFixture(
            seedRosterPeer: seedRosterPeer,
            acceptingClock: acceptingClock,
            acceptingLANHosts: acceptingLANHosts)
        do {
            try await body(fixture)
            await fixture.stop()
        } catch {
            await fixture.stop()
            throw error
        }
    }

    private func expectPairingFailure(_ task: Task<MeshPeer, Error>) async {
        do {
            _ = try await task.value
            Issue.record("Pairing unexpectedly succeeded")
        } catch {}
    }
}

private final class PairingEndToEndNodeFixture: @unchecked Sendable {
    let accepting = PairingEndToEndNodeEndpoint(
        host: "accepting.loopback", port: 41_001)
    let joining = PairingEndToEndNodeEndpoint(
        host: "joining.loopback", port: 42_001)
    let acceptingDelegate = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
        canModifyToolInput: true,
        allowAlwaysScopes: [],
        canSyncRoster: true))
    let joiningDelegate = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
        canModifyToolInput: true,
        allowAlwaysScopes: [],
        canSyncRoster: true))
    let acceptingNode: HydrangeaNode
    let joiningNode: HydrangeaNode
    let rosterPeerID: String

    init(
        seedRosterPeer: Bool,
        acceptingClock: NodeTestClockProbe?,
        acceptingLANHosts: [String]?
    ) async {
        accepting.clock = acceptingClock
        accepting.injectedLANHosts = acceptingLANHosts
        accepting.dialer.connect(to: joining.listener)
        joining.dialer.connect(to: accepting.listener)
        acceptingNode = accepting.makeNode(
            name: "Accepting Mac",
            delegate: acceptingDelegate)
        joiningNode = joining.makeNode(
            name: "Joining Mac",
            delegate: joiningDelegate)

        let rosterIdentity = DeviceIdentity()
        rosterPeerID = rosterIdentity.hostID
        if seedRosterPeer {
            await accepting.store.upsert(PairedDevice(
                deviceID: rosterIdentity.hostID,
                label: "Roster Mac",
                staticPublicKey: rosterIdentity.staticPublicKey,
                scope: .control,
                pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
                kind: .mac,
                capabilities: .hostAndAgents))
        }

        await acceptingNode.start()
        await joiningNode.start()
        #expect(await nodeTestEventually {
            let accepting = await self.acceptingNode.diagnostics.serverSnapshot()
            let joining = await self.joiningNode.diagnostics.serverSnapshot()
            return accepting.state == .running && joining.state == .running
        })
    }

    func acceptingRequest() async throws -> HydrangeaInboundPairingRequest {
        #expect(await nodeTestEventually {
            await self.acceptingDelegate.requests().count == 1
        })
        return try #require(await acceptingDelegate.requests().first)
    }

    func stop() async {
        await joiningNode.stop()
        await acceptingNode.stop()
    }
}

private final class PairingEndToEndNodeEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let listener = PairingEndToEndListener()
    let dialer = PairingEndToEndDialer()
    let host: String
    let port: UInt16
    var clock: NodeTestClockProbe?
    var injectedLANHosts: [String]?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func makeNode(name: String, delegate: NodeTestHostDelegate) -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegate,
            hostControl: delegate)
        let injectedCandidates: (@Sendable (UInt16) -> [WireLANEndpoint])?
        if let injectedLANHosts {
            injectedCandidates = { port in
                injectedLANHosts.map { WireLANEndpoint(host: $0, port: port) }
            }
        } else {
            injectedCandidates = nil
        }
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(
            load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
            })
        dependencies.pairedStoreURL = nil
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [listener, host, port] _ in
                HydrangeaLANListenerCandidate(
                    listener: listener,
                    assignedPort: { port },
                    localHost: { host },
                    injectedCandidates: injectedCandidates)
            },
            makeComposite: dependencies.listenerFactory.makeComposite)
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { identity, bridge, store, pushRelay, direct, membership in
                SyncHost(
                    identity: identity,
                    bridge: bridge,
                    store: store,
                    pushRelay: pushRelay,
                    relayMembership: membership,
                    dedupGrace: .milliseconds(20),
                    directPathEnabled: direct)
            },
            startHost: { host, listener in try await host.start(listener: listener) },
            stopHost: { host in await host.stop() })
        dependencies.persistenceRuntime = .nodeTest
        dependencies.durabilityRuntimeFactory = .nodeTestInert
        if let clock {
            dependencies.clock = HydrangeaNodeClock(
                now: { Date(timeIntervalSince1970: 1_700_000_000) },
                sleep: { duration in try await clock.sleep(duration) })
        }
        var clientDependencies = dependencies.clientDependencies
        clientDependencies.peerRuntimeFactory = HydrangeaPeerRuntimeFactory {
            [dialer] _, identity, store, discovery, inheritedConfig in
            var config = inheritedConfig
            config.maxReconnectDelay = .milliseconds(50)
            config.idleRecheckDelay = .milliseconds(50)
            config.directEnabled = false
            return PairingEndToEndPeerRuntime(client: PeerClient(
                identity: identity,
                store: store,
                dialer: dialer,
                config: config,
                discovery: discovery))
        }
        clientDependencies.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
        clientDependencies.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
        dependencies.clientDependencies = clientDependencies

        return HydrangeaNode(
            uncheckedForTesting: HydrangeaNode.Configuration(
                hostName: name,
                selfKind: .mac,
                transports: TransportSelection(enabled: [.lan], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: FileManager.default.temporaryDirectory
                    .appendingPathComponent("pairing-e2e-\(UUID().uuidString)"),
                profile: .headless),
            delegates: HydrangeaNode.Delegates(
                host: delegate,
                durability: NodeTestEmptyDurabilityDataSource(),
                dispatch: nil),
            serverDependencies: dependencies)
    }
}

private final class PairingEndToEndMemoryChannel: FrameChannel, @unchecked Sendable {
    let peerDescription: String
    let transport: SyncTransportHint?
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var peer: PairingEndToEndMemoryChannel?

    private init(name: String, transport: SyncTransportHint?) {
        peerDescription = name
        self.transport = transport
        (stream, continuation) = AsyncStream.makeStream()
    }

    func frames() -> AsyncStream<Data> { stream }
    func send(_ frame: Data) { peer?.continuation.yield(frame) }
    func close() {
        continuation.finish()
        peer?.continuation.finish()
    }

    static func pair(transport: SyncTransportHint?)
        -> (client: PairingEndToEndMemoryChannel, server: PairingEndToEndMemoryChannel)
    {
        let client = PairingEndToEndMemoryChannel(name: "client", transport: transport)
        let server = PairingEndToEndMemoryChannel(name: "server", transport: transport)
        client.peer = server
        server.peer = client
        return (client, server)
    }
}

private final class PairingEndToEndListener: SyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    func start() throws -> AsyncStream<any FrameChannel> {
        AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
        }
    }

    func push(_ channel: any FrameChannel) {
        lock.withLock { continuation }?.yield(channel)
    }

    func stop() {
        let open = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        open?.finish()
    }
}

private final class PairingEndToEndDialer: PeerDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var destination: PairingEndToEndListener?
    private var attempts: [PeerEndpoint] = []

    var dialed: [PeerEndpoint] { lock.withLock { attempts } }

    func connect(to listener: PairingEndToEndListener) {
        lock.withLock { destination = listener }
    }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let listener = lock.withLock { () -> PairingEndToEndListener? in
            attempts.append(endpoint)
            return destination
        }
        guard let listener else {
            throw PeerDialError.unreachable("loopback route is not connected")
        }
        let channels = PairingEndToEndMemoryChannel.pair(transport: endpoint.transport)
        listener.push(channels.server)
        return channels.client
    }
}

private struct PairingEndToEndPeerRuntime: HydrangeaPeerClientRuntime {
    let client: PeerClient

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async { await client.setMeshRosterHandler(handler) }
    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async { await client.setRunnerPoolCredentialHandler(handler) }
    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async {
        await client.setCredentialHandlers(
            manifest: manifest, seal: seal, landUpdate: landUpdate,
            landRevocation: landRevocation)
    }
    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async { await client.setIntelligenceExecutor(handler) }
    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async { await client.setCastHandlers(cursors: cursors, ingest: ingest) }
    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async { await client.setRevertHandler(handler) }
    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async { await client.setChatStartedHandler(handler) }
    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async { await client.setProjectCreatedHandler(handler) }
    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async { await client.setAppMessageHandler(handler) }
    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        await client.setLocalAddresses(addresses)
    }
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> { await client.start() }
    func stop() async { await client.stop() }
    func presences() async -> [PeerClient.PeerPresence] { await client.presences() }
    func reconcile() async { await client.reconcile() }
    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        try await client.pair(with: code)
    }
    func pushRoster(_ push: MeshRosterPush) async { await client.pushRoster(push) }
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        await client.pushCredentialRevocation(tombstones)
    }
    func networkPathChanged() async { await client.networkPathChanged() }
    func openRemoteSession(
        _ sessionID: SessionID, on deviceID: String, sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await client.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
    }
    func closeRemoteSession() async { await client.closeRemoteSession() }
    func sendRemoteInput(
        _ input: AgentInput, to sessionID: SessionID, on deviceID: String
    ) async -> SyncClient.SendResult {
        await client.sendRemoteInput(input, to: sessionID, on: deviceID)
    }
    func respondRemoteApproval(
        _ id: ApprovalID, _ decision: Decision, on deviceID: String
    ) async -> SyncClient.SendResult { await client.respondRemoteApproval(id, decision, on: deviceID) }
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        await client.sendCommand(message, to: deviceID)
    }
    func fetchTranscript(
        _ sessionID: SessionID, afterSeq: UInt64, from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await client.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }
    func canTransfer(to deviceID: String) async -> Bool { await client.canTransfer(to: deviceID) }
    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        await client.openTransferChannel(to: deviceID)
    }
    func closeTransferChannel(to deviceID: String) async {
        await client.closeTransferChannel(to: deviceID)
    }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { await client.setHydrangeaHeadObserver(observer) }
    func fetchHydrangeaHeads(
        projectUUID: UUID?, from deviceID: String
    ) async -> [HydrangeaHead]? {
        await client.fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaManifests(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaManifests(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaShards(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaShards(ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func hydrangeaLockAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        from deviceID: String, onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await client.hydrangeaLockAcquire(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, from: deviceID, onQueued: onQueued)
    }
    func hydrangeaLockRelease(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String]?,
        requiredHeads: [HydrangeaHead], from deviceID: String
    ) async -> Bool {
        await client.hydrangeaLockRelease(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, requiredHeads: requiredHeads, from: deviceID)
    }
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        await client.refreshAfterWake(reconnectStaleTransports: reconnectStaleTransports)
    }
}
