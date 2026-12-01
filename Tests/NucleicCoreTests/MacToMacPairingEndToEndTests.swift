import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

@MainActor
@Suite(
    "Mac-to-Mac pairing end to end", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct MacToMacPairingEndToEndTests {
    @Test("Pairing QR keeps only the four preferred LAN candidates")
    func pairingQRCapsLANCandidates() async throws {
        let hosts = (1...12).map { "10.0.0.\($0)" }
        try await withFixture(acceptingLANHosts: hosts) { fixture in
            let code = try await fixture.openPairingWindow()
            let payload = try PairingPayload(qrString: code)
            let expected = hosts.prefix(4).map {
                WireLANEndpoint(host: $0, port: fixture.accepting.port)
            }

            #expect(payload.lanCandidates == expected)
            #expect(payload.lanHost == hosts[0])
            #expect(payload.lanPort == fixture.accepting.port)
        }
    }

    @Test("Join drives the AppStore approval route and converges both nodes")
    func joinThroughAppStoreCompletesTheWholeCeremony() async throws {
        try await withFixture(seedRosterPeer: true) { fixture in
            let code = try await fixture.openPairingWindow()
            let payload = try PairingPayload(qrString: code)
            #expect(payload.hostName == "Accepting Mac")
            #expect(payload.hostStaticKey == fixture.accepting.identity.staticPublicKey)
            #expect(payload.pairingSecret.count == 32)
            #expect(payload.lanCandidates?.isEmpty == false)
            #expect(payload.lanPort == fixture.accepting.port)

            let join = Task {
                try await fixture.joiningNode.joinMesh(with: code)
            }
            let request = try await fixture.projectedRequest()
            #expect(request.deviceID == fixture.joining.identity.hostID)
            #expect(request.label == "Joining Mac")
            #expect(request.fingerprint.replacingOccurrences(of: " ", with: "")
                == DeviceIdentity.fingerprint(
                    ofStaticKey: fixture.joining.identity.staticPublicKey).uppercased())

            // This exact call is the regression boundary: it is what the macOS Join button calls.
            fixture.acceptingApp.store.answerPendingMacPairing(
                true,
                requestID: request.requestID)

            let welcome = try await join.value
            #expect(welcome.deviceID == fixture.accepting.identity.hostID)
            #expect(welcome.label == "Accepting Mac")
            #expect(welcome.grantedScope == .control)

            let acceptingPins = await poll(timeout: .seconds(5)) {
                let rows = await fixture.accepting.store.all()
                return rows.contains { $0.deviceID == fixture.joining.identity.hostID }
                    ? rows : []
            }
            let joiningPins = await poll(timeout: .seconds(5)) {
                let rows = await fixture.joining.store.all()
                let expected = [fixture.accepting.identity.hostID, fixture.rosterPeerID]
                return expected.allSatisfy { id in rows.contains { $0.deviceID == id } }
                    ? rows : []
            }
            #expect(acceptingPins.first {
                $0.deviceID == fixture.joining.identity.hostID
            }?.staticPublicKey == fixture.joining.identity.staticPublicKey)
            #expect(joiningPins.first {
                $0.deviceID == fixture.accepting.identity.hostID
            }?.staticPublicKey == fixture.accepting.identity.staticPublicKey)

            #expect(await hydrangeaEventually(timeout: .seconds(5)) {
                await MainActor.run {
                    Set(fixture.acceptingApp.store.pairedDevices.map(\.deviceID))
                        .isSuperset(of: [fixture.joining.identity.hostID, fixture.rosterPeerID])
                }
            })
            #expect(await hydrangeaEventually(timeout: .seconds(5)) {
                await MainActor.run {
                    Set(fixture.joiningApp.store.pairedDevices.map(\.deviceID))
                        .isSuperset(of: [fixture.accepting.identity.hostID, fixture.rosterPeerID])
                }
            })

            // `pair` closes its temporary XXpsk0 channel. A second dial can only be the managed,
            // pinned-key IK path; the live peer projections prove Welcome/presence completed.
            #expect(await hydrangeaEventually(timeout: .seconds(5)) {
                await MainActor.run {
                    fixture.joining.dialer.dialed.count >= 2
                        && fixture.joiningApp.store.meshPeers.contains {
                            $0.deviceID == fixture.accepting.identity.hostID && $0.connected
                        }
                }
            })
            #expect(await hydrangeaEventually(timeout: .seconds(5)) {
                await MainActor.run {
                    fixture.acceptingApp.store.meshPeers.contains {
                        $0.deviceID == fixture.joining.identity.hostID && $0.connected
                    }
                }
            })
            #expect(await hydrangeaEventually(timeout: .seconds(5)) {
                await MainActor.run {
                    fixture.joiningApp.store.meshPeers.contains {
                        $0.deviceID == fixture.rosterPeerID
                    }
                }
            })
        }
    }

    @Test("Cancel through AppStore is terminal and pins neither side")
    func cancelThroughAppStorePinsNothing() async throws {
        try await withFixture { fixture in
            let code = try await fixture.openPairingWindow()
            let join = Task { try await fixture.joiningNode.joinMesh(with: code) }
            let request = try await fixture.projectedRequest()

            fixture.acceptingApp.store.answerPendingMacPairing(
                false,
                requestID: request.requestID)

            await expectPairingFailure(join)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
            #expect(await hydrangeaEventually {
                await MainActor.run {
                    fixture.acceptingApp.store.macPairApprovalState == .closed
                }
            })
            #expect(fixture.acceptingApp.store.pendingMacPairRequest == nil)
        }
    }

    @Test("A stale AppStore request ID is a no-op")
    func staleRequestIDDoesNotSettleTheCeremony() async throws {
        try await withFixture { fixture in
            let code = try await fixture.openPairingWindow()
            let join = Task { try await fixture.joiningNode.joinMesh(with: code) }
            let request = try await fixture.projectedRequest()

            fixture.acceptingApp.store.answerPendingMacPairing(true, requestID: UUID())
            #expect(fixture.acceptingApp.store.pendingMacPairRequest == request)
            #expect(fixture.acceptingApp.store.macPairApprovalState == .awaiting(request))
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)

            fixture.acceptingApp.store.answerPendingMacPairing(
                false,
                requestID: request.requestID)
            await expectPairingFailure(join)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
        }
    }

    @Test("Approval after the node timeout fails closed")
    func approvalAfterTimeoutPinsNothing() async throws {
        let clock = PairingEndToEndClock()
        try await withFixture(acceptingClock: clock) { fixture in
            let code = try await fixture.openPairingWindow()
            let join = Task { try await fixture.joiningNode.joinMesh(with: code) }
            let request = try await fixture.projectedRequest()

            await clock.waitUntilSleeping(for: .seconds(120))
            await clock.releaseOne(for: .seconds(120))
            await expectPairingFailure(join)
            #expect(await hydrangeaEventually {
                await MainActor.run {
                    fixture.acceptingApp.store.macPairApprovalState == .closed
                }
            })

            fixture.acceptingApp.store.answerPendingMacPairing(
                true,
                requestID: request.requestID)
            #expect(fixture.acceptingApp.store.macPairApprovalState == .closed)
            #expect(fixture.acceptingApp.store.pendingMacPairRequest == nil)
            #expect(await fixture.accepting.store.all().isEmpty)
            #expect(await fixture.joining.store.all().isEmpty)
        }
    }

    private func withFixture(
        seedRosterPeer: Bool = false,
        acceptingClock: PairingEndToEndClock? = nil,
        acceptingLANHosts: [String]? = nil,
        body: @MainActor (PairingEndToEndAppFixture) async throws -> Void
    ) async throws {
        let fixture = try await PairingEndToEndAppFixture(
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

@MainActor
private final class PairingEndToEndAppFixture {
    let accepting = PairingEndToEndEndpoint(
        host: "accepting.loopback", port: 41_001)
    let joining = PairingEndToEndEndpoint(
        host: "joining.loopback", port: 42_001)
    let acceptingApp: AppStoreHydrangeaFixture
    let joiningApp: AppStoreHydrangeaFixture
    let rosterPeerID: String

    var joiningNode: HydrangeaNode { joiningApp.store.hydrangeaNode! }

    init(
        seedRosterPeer: Bool,
        acceptingClock: PairingEndToEndClock?,
        acceptingLANHosts: [String]?
    ) async throws {
        accepting.clock = acceptingClock
        accepting.injectedLANHosts = acceptingLANHosts
        acceptingApp = try await AppStoreHydrangeaFixture()
        joiningApp = try await AppStoreHydrangeaFixture()
        acceptingApp.store.syncHostName = "Accepting Mac"
        joiningApp.store.syncHostName = "Joining Mac"
        acceptingApp.store.meshAutoApprovePairing = false
        joiningApp.store.meshAutoApprovePairing = false
        accepting.dialer.connect(to: joining.listener)
        joining.dialer.connect(to: accepting.listener)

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

        AppStore.hydrangeaNodeServerDependenciesOverride = {
            [acceptingApp, joiningApp, accepting, joining] store, live in
            if store === acceptingApp.store { return accepting.install(in: live) }
            if store === joiningApp.store { return joining.install(in: live) }
            return live
        }
        await acceptingApp.store.startSyncServer()
        await joiningApp.store.startSyncServer()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                acceptingApp.store.syncRunning && joiningApp.store.syncRunning
                    && acceptingApp.store.hydrangeaNode != nil
                    && joiningApp.store.hydrangeaNode != nil
            }
        })
    }

    func openPairingWindow() async throws -> String {
        await acceptingApp.store.beginPairing()
        return try #require(acceptingApp.store.pairingQR)
    }

    func projectedRequest() async throws -> MacPairRequest {
        #expect(await hydrangeaEventually {
            await MainActor.run {
                self.acceptingApp.store.pendingMacPairRequest != nil
            }
        })
        return try #require(acceptingApp.store.pendingMacPairRequest)
    }

    func stop() async {
        await joiningApp.store.stopSyncServer()
        await acceptingApp.store.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        joiningApp.cleanup()
        acceptingApp.cleanup()
    }
}

private final class PairingEndToEndEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let listener = ManualListener()
    let dialer = PairingEndToEndDialer()
    let host: String
    let port: UInt16
    var clock: PairingEndToEndClock?
    var injectedLANHosts: [String]?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func install(in live: HydrangeaNodeServerDependencies)
        -> HydrangeaNodeServerDependencies
    {
        var dependencies = live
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
            makeComposite: live.listenerFactory.makeComposite)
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
        if let clock {
            dependencies.clock = HydrangeaNodeClock(
                now: { Date(timeIntervalSince1970: 1_700_000_000) },
                sleep: { duration in try await clock.sleep(for: duration) })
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
        return dependencies
    }
}

/// The shared in-memory channel is retained; this tiny router deliberately ignores the host string
/// so the test remains deterministic on Darwin, where live interface candidates supersede the
/// injected fallback hostname in `lanCandidates`.
private final class PairingEndToEndDialer: PeerDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var destination: ManualListener?
    private var attempts: [PeerEndpoint] = []

    var dialed: [PeerEndpoint] { lock.withLock { attempts } }

    func connect(to listener: ManualListener) {
        lock.withLock { destination = listener }
    }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let listener = lock.withLock { () -> ManualListener? in
            attempts.append(endpoint)
            return destination
        }
        guard let listener else {
            throw PeerDialError.unreachable("loopback route is not connected")
        }
        let channels = MemoryChannel.pair(transport: endpoint.transport)
        listener.push(channels.server)
        return channels.client
    }
}

private actor PairingEndToEndClock {
    private struct Sleeper {
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private var sleepers: [UUID: Sleeper] = [:]
    /// How many sleeps each duration has *ever* started. Monotonic on purpose: polling the live
    /// `sleepers` set can miss a sleeper that arrives and is released between two polls, whereas a
    /// counter that only grows cannot lose the edge.
    private var startsByDuration: [Duration: Int] = [:]

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers[id] = Sleeper(duration: duration, continuation: continuation)
                startsByDuration[duration, default: 0] += 1
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func startCount(for duration: Duration) -> Int { startsByDuration[duration] ?? 0 }

    /// Bounded, and fails rather than parking — see `hydrangeaWaitOrFail`.
    nonisolated func waitUntilSleeping(
        for duration: Duration,
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) async {
        await hydrangeaWaitOrFail(
            timeout: timeout, fileID: fileID, filePath: filePath, line: line, column: column,
            outstanding: { "no sleep on \(duration) ever started" },
            until: { await self.startCount(for: duration) >= 1 })
    }

    /// Reports when no sleeper matches, instead of returning silently — a miss here strands
    /// whatever the caller waits on next.
    func releaseOne(
        for duration: Duration,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) {
        guard let (id, sleeper) = sleepers.first(where: { $0.value.duration == duration }) else {
            Issue.record(
                """
                no sleeper is parked on \(duration), so nothing was released \
                (outstanding: \(sleepers.values.map { "\($0.duration)" }.sorted()))
                """,
                sourceLocation: SourceLocation(
                    fileID: fileID, filePath: filePath, line: line, column: column))
            return
        }
        sleepers[id] = nil
        sleeper.continuation.resume()
    }

    private func cancel(id: UUID) {
        guard let sleeper = sleepers.removeValue(forKey: id) else { return }
        sleeper.continuation.resume(throwing: CancellationError())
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
