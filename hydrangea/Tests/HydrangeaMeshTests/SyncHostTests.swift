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

    /// `start` is the readiness boundary its lifecycle callers use. In particular, the Hydrangea
    /// node publishes a running generation after it returns. Pin that the host has subscribed to
    /// every bridge event before crossing that boundary; acquiring the stream later in an
    /// unstructured task loses any session/event emitted in the gap.
    @Test func startWaitsForBroadcastSubscription() async throws {
        let bridge = FakeSyncBridge(
            sessions: [], broadcastRegistrationDelay: .milliseconds(50))
        let host = SyncHost(identity: DeviceIdentity(), bridge: bridge)
        let listener = ManualListener()

        let start = Task { try await host.start(listener: listener) }
        while await bridge.broadcastSubscriptionStartedCount == 0 {
            await Task.yield()
        }

        #expect(listener.startCount == 0)
        try await start.value
        #expect(await bridge.broadcastSubscriptionCount == 1)
        #expect(listener.startCount == 1)
        await host.stop()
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

    /// Fleet-gate ingestion, accept side (SDK design §7.1.1, §7.4 steps 2/5) — and the case that
    /// justifies carrying the capability on `WireClientCapabilities` and not on `WireCapabilities`
    /// alone. A host never sees a dialing peer's `Welcome`; `Hello` is the only thing that reaches
    /// it. Put the field only on the answer and this row can never be filled from an inbound
    /// connection, so every peer that only ever dials in reads as unattested forever — and the
    /// gate would then be understating the fleet rather than overstating it, which is the failure
    /// direction that silently keeps the floor down.
    @Test func inboundHelloRecordsPeerWireObservation() async throws {
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []), store: store)
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()

        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mac-b", deviceLabel: "Mac B",
            releaseChannel: .beta,
            clientCaps: WireClientCapabilities(
                mesh: 1, canOpenSealedV2: true, canRestoreHydrangeaRetainedRootsV1: true),
            protocolVersion: HydrangeaWireDialect.v2.rawValue)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor {
            if case .ready = $0 { return true }
            return false
        }

        let pinned = await poll { (await store.all()).filter { $0.deviceID == "mac-b" } }
        let observation = try #require(pinned.first?.wireObservation)
        #expect(observation.canOpenSealedV2At != nil)
        #expect(observation.lastAdvertisedCanOpenSealedV2)
        // The retention capability rides the same `Hello` for the same asymmetry reason, and is
        // ingested by the same sticky rule — a peer that only ever dials in must still be able to
        // attest that it honors pinned restore roots, or a deletion gate reads it as unattested
        // forever and collects the manifests an older-generation restore needs.
        #expect(observation.canRestoreHydrangeaRetainedRootsV1At != nil)
        #expect(observation.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1)
        #expect(observation.maxDecodableWireDialect == SyncProtocol.version)
        #expect(observation.negotiatedWireDialect == HydrangeaWireDialect.v2.rawValue)
        #expect(observation.channel == .beta)

        await host.stop()
    }

    @Test func relayMembershipPushedAfterHello() async throws {
        // With a minter installed (the relay method is on), every registered device gets a
        // relayMembership push bound to its own deviceID — how pre-relay pairings adopt the
        // relay and how the token refreshes (mesh P2).
        let bridge = FakeSyncBridge(sessions: [])
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(),
            relayMembership: { deviceID in
                WireRelayMembership(roomID: "room-1", token: "m.\(deviceID)", exp: 123)
            })
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-9",
            deviceLabel: "Phone")
        let recorder = EventRecorder()
        await recorder.consume(client.start())

        let event = await recorder.waitFor {
            if case .relayMembership = $0 { return true } else { return false }
        }
        guard case .relayMembership(let membership) = event else {
            Issue.record("no relayMembership push"); return
        }
        #expect(membership.roomID == "room-1")
        #expect(membership.token == "m.iphone-9")
        await host.stop()
    }

    @Test func pairingQRCarriesRelayBootstrap() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let host = SyncHost(identity: DeviceIdentity(), bridge: bridge)
        let payload = await host.beginPairing(
            relay: WireRelayMembership(roomID: "room-2", token: "boot.tok", url: "https://edge.dev"))
        #expect(payload.relayRoomID == "room-2")
        #expect(payload.relayMembershipToken == "boot.tok")
        #expect(payload.relayURL == "https://edge.dev")
        // And it survives the QR round-trip old decoders already tolerate.
        let decoded = try PairingPayload(qrString: payload.qrString())
        #expect(decoded.relayMembershipToken == "boot.tok")
        await host.stop()
    }

    @Test func intelligenceWorkerRegistersAndRoundTripsAJob() async throws {
        // A client advertising `canProvideIntelligence` + a profile must be enrolled with the
        // bridge (→ the mesh AFM queue), receive a pushed `intelligenceRequest` through its
        // registration's send leg, and its `intelligenceResult` must land back at the bridge
        // tagged with its deviceID (HYDRANGEA_RUNNER §5, item 6).
        let bridge = FakeSyncBridge(sessions: [])
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mac-worker",
            deviceLabel: "Worker Mac",
            clientCaps: WireClientCapabilities(
                mesh: 1, canProvideIntelligence: true,
                intelligenceProfile: IntelligenceWorkerProfile(
                    deviceClass: .desktop, chip: "Apple M4 Pro")))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        // Registration reaches the bridge with the advertised profile.
        let workers = await poll { await bridge.intelligenceWorkers }
        #expect(workers.first?.deviceID == "mac-worker")
        #expect(workers.first?.profile.deviceClass == .desktop)
        #expect(workers.first?.profile.chip == "Apple M4 Pro")

        // Push a job through the registration's send leg → the client sees the request…
        let request = WireIntelligenceRequest(
            id: "job-1", kind: .classifyTurn, inputs: ["all done"],
            deadlineSeconds: 5, priority: .completion)
        await bridge.pushIntelligenceRequest(request, to: "mac-worker")
        let event = await recorder.waitFor {
            if case .intelligenceRequest = $0 { return true } else { return false }
        }
        guard case .intelligenceRequest(let received) = event else {
            Issue.record("no intelligenceRequest"); return
        }
        #expect(received == request)

        // …and its answer lands back at the bridge, tagged with the worker's deviceID.
        await client.send(.intelligenceResult(
            WireIntelligenceResult(id: "job-1", outputs: ["DONE"])))
        let results = await poll { await bridge.intelligenceResults }
        #expect(results.first?.result.id == "job-1")
        #expect(results.first?.result.outputs == ["DONE"])
        #expect(results.first?.from == "mac-worker")
        await host.stop()
    }

    @Test func clientWithoutIntelligenceCapabilityNeverRegisters() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let (host, _, _, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        // Give registration side-effects a beat, then confirm none happened for this client.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await bridge.intelligenceWorkers.isEmpty)
        await host.stop()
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

    @Test func canaryRemoteMayPairWithLocalHost() async throws {
        // The deliberate exception: a canary remote is allowed onto a local dev host.
        let bridge = FakeSyncBridge(releaseChannel: .local)
        let (host, _, _, recorder, _) = try await makePaired(bridge: bridge, clientChannel: .canary)

        let ready = await recorder.waitFor { if case .ready = $0 { return true } else if case .wireError = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("expected welcome"); return }
        #expect(welcome.channel == .local)
        #expect(await host.pairedDevices().count == 1)
        await host.stop()
    }

    @Test func listAndSubscribeProjectHostState() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1")], snapshots: [SessionID(rawValue: "s1"): snapshot(for: "s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.listSessions)
        let list = await recorder.waitFor { if case .sessionList = $0 { return true } else { return false } }
        guard case .sessionList(let summaries) = list else { Issue.record("no list"); return }
        #expect(summaries == [summary("s1")])

        await client.send(.subscribe(Subscribe(sessionID: SessionID(rawValue: "s1"), sinceSeq: nil, verbosity: .full)))
        let snap = await recorder.waitFor { if case .snapshot = $0 { return true } else { return false } }
        guard case .snapshot(let s) = snap else { Issue.record("no snapshot"); return }
        #expect(s.summary.sessionID == SessionID(rawValue: "s1"))
        #expect(s.cursor == 10)
        await host.stop()
    }

    @Test func listPeersReturnsTheHostsMeshPeers() async throws {
        // Mesh P4: a client asks for the host's peer list; the host answers from the bridge.
        let peers = [
            PeerSummary(deviceID: "mac-b", label: "Work Mac", kind: .mac,
                        capabilities: .hostAndAgents, online: true),
            PeerSummary(deviceID: "iphone-2", label: "iPhone", kind: .iphone),
        ]
        let bridge = FakeSyncBridge(peers: peers)
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        // The host advertises the capability so a real client would know it may ask.
        #expect(bridge.capabilities.canListPeers == false)  // FakeSyncBridge default; real host sets true

        await client.send(.listPeers)
        let event = await recorder.waitFor { if case .peerList = $0 { return true } else { return false } }
        guard case .peerList(let got) = event else { Issue.record("no peerList"); return }
        #expect(got == peers)
        await host.stop()
    }

    @Test func peerRecordedWithDeviceKindAtPairing() async throws {
        // A Mac peer pairs advertising deviceKind=mac + host capabilities; the host pins it.
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let peerIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()

        let client = SyncClient(
            channel: clientCh, identity: peerIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mac-b",
            deviceLabel: "Work Mac", scopeClaim: .control,
            deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        let devices = await host.pairedDevices()
        #expect(devices.first?.kind == .mac)
        #expect(devices.first?.capabilities.canHost == true)
        #expect(devices.first?.capabilities.canRunAgents == true)
        await host.stop()
    }

    // MARK: Mesh P4 remainder — dedup, addresses, addressUpdate, mac-pairing confirm

    /// A second authenticated connection from the same device evicts the first after the
    /// grace period (keep-newest), while the new one stays up.
    @Test func duplicateConnectionForSameDeviceClosesTheOlder() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let phoneIdentity = DeviceIdentity()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(),
            dedupGrace: .milliseconds(50))
        let listener = ManualListener()
        try await host.start(listener: listener)

        let (c1, s1) = MemoryChannel.pair()
        listener.push(s1)
        let payload = await host.beginPairing()
        let first = SyncClient(
            channel: c1, identity: phoneIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-1", deviceLabel: "iPhone")
        let rec1 = EventRecorder()
        await rec1.consume(first.start())
        _ = await rec1.waitFor { if case .ready = $0 { return true } else { return false } }

        // Same device reconnects over a new socket (Wi-Fi blip, path change).
        let (c2, s2) = MemoryChannel.pair()
        listener.push(s2)
        let second = SyncClient(
            channel: c2, identity: phoneIdentity, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: "iphone-1", deviceLabel: "iPhone")
        let rec2 = EventRecorder()
        await rec2.consume(second.start())
        _ = await rec2.waitFor { if case .ready = $0 { return true } else { return false } }

        // The older connection is closed once the grace elapses…
        _ = await rec1.waitFor { if case .closed = $0 { return true } else { return false } }
        // …and the newer one still answers.
        await second.send(.ping)
        await second.send(.listSessions)
        _ = await rec2.waitFor { if case .sessionList = $0 { return true } else { return false } }
        #expect(await host.connectedDeviceIDs() == ["iphone-1"])
        await host.stop()
    }

    /// Different devices coexist — dedup keys strictly on deviceID.
    @Test func distinctDevicesKeepBothConnections() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(),
            dedupGrace: .milliseconds(50))
        let listener = ManualListener()
        try await host.start(listener: listener)

        var recorders: [EventRecorder] = []
        for name in ["iphone-1", "mac-b"] {
            let (clientCh, serverCh) = MemoryChannel.pair()
            listener.push(serverCh)
            let payload = await host.beginPairing()
            let client = SyncClient(
                channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
                mode: .pair(secret: payload.pairingSecret), deviceID: name, deviceLabel: name)
            let recorder = EventRecorder()
            await recorder.consume(client.start())
            _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
            recorders.append(recorder)
        }

        // Outlive the dedup grace, then check both still hold connections.
        try await Task.sleep(for: .milliseconds(150))
        #expect(await host.connectedDeviceIDs() == ["iphone-1", "mac-b"])
        await host.stop()
    }

    /// `Hello.addresses` lands in the store at pairing; `Welcome.addresses` comes from the
    /// bridge — both ends refresh reconnect hints on every connect.
    @Test func addressesExchangedAtHello() async throws {
        let hostAddresses = PeerAddresses(lanHint: "192.168.1.5:52000", tailnet: "100.64.0.1")
        let clientAddresses = PeerAddresses(lanHint: "192.168.1.9:53111")
        let bridge = FakeSyncBridge(localAddresses: hostAddresses)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()

        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mac-b", deviceLabel: "Work Mac",
            deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true),
            addresses: clientAddresses)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let ready = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("no welcome"); return }
        #expect(welcome.addresses == hostAddresses)
        let pinned = await poll { await store.all() }
        #expect(pinned.first?.addresses == clientAddresses)
        await host.stop()
    }

    /// `addressUpdate` refreshes the sender's own stored addresses mid-connection.
    @Test func addressUpdateRefreshesTheStore() async throws {
        let bridge = FakeSyncBridge()
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        let fresh = PeerAddresses(lanHint: "10.0.1.4:50123", tailnet: "100.64.0.2")
        await client.send(.addressUpdate(fresh))
        let updated = await poll { (await host.pairedDevices()).filter { $0.addresses == fresh } }
        #expect(updated.first?.deviceID == "iphone-1")
        await host.stop()
    }

    /// Pairing a Mac consults the bridge (the accepting Mac's user confirms); a decline
    /// rejects the pairing and pins nothing. Phones never hit the gate.
    @Test func macPairingDeclinedByBridgePinsNothing() async throws {
        let bridge = FakeSyncBridge()
        await bridge.setApproveMacPairing(false)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()

        let clientIdentity = DeviceIdentity()
        let client = SyncClient(
            channel: clientCh, identity: clientIdentity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mac-b", deviceLabel: "Work Mac",
            scopeClaim: .control, deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome = await recorder.waitFor {
            if case .wireError = $0 { return true }
            if case .ready = $0 { return true }
            return false
        }
        guard case .wireError(let wire) = outcome else { Issue.record("expected a decline"); return }
        #expect(wire.code == .unauthorized)
        #expect(await store.all().isEmpty)
        let asked = await bridge.macPairingRequests
        #expect(asked.first?.deviceID == "mac-b")
        #expect(asked.first?.staticPublicKey == clientIdentity.staticPublicKey)
        await host.stop()
    }

    /// T3-7 (owner decision u): a phone meets the pairing sheet like every other kind. A `Hello`
    /// with no `deviceKind` reads as `iphone` and reaches the bridge's ask; declined, the phone is
    /// refused and nothing is pinned. (It was trust on first use before T3.)
    @Test func phonePairingAsksLikeAnyDevice() async throws {
        let bridge = FakeSyncBridge()
        await bridge.setApproveMacPairing(false)
        let (host, _, _, recorder, phone) = try await makePaired(bridge: bridge)
        let outcome = await recorder.waitFor {
            if case .ready = $0 { return true }
            if case .wireError = $0 { return true }
            return false
        }
        guard case .wireError(let wire) = outcome else {
            Issue.record("a declined phone was welcomed"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(wire.message == MeshPairing.declinedMessage)
        let ask = try #require(await bridge.inboundPairingAsks.first)
        #expect(await bridge.inboundPairingAsks.count == 1)
        #expect(ask.kind == .iphone)
        #expect(ask.staticPublicKey == phone.staticPublicKey)
        #expect(await host.pairedDevices().isEmpty)
        await host.stop()
    }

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

    /// T3 finding 3: a member runner (pinned `cloud`) that reconnects declaring `mac` is asked about, although both
    /// kinds own sessions, because a member Mac introduces members and signs grants. Declined: refused, and the pin
    /// stays `cloud`, so the runner still introduces only holds and ends none. Approved: the pin becomes `mac`.
    @Test func runnerReconnectingAsMacIsAskedAndStaysARunnerWhenDeclined() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let runner = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: runner.hostID, label: "Runner", staticPublicKey: runner.staticPublicKey,
            signingPublicKey: runner.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .cloud, capabilities: .hostAndAgents))
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        func reconnectAsMac() async -> SyncClient.Event {
            let (client, server) = MemoryChannel.pair()
            listener.push(server)
            let asMac = SyncClient(
                channel: client, identity: runner, hostStaticKey: hostIdentity.staticPublicKey,
                mode: .reconnect, deviceID: runner.hostID, deviceLabel: "Runner",
                deviceKind: PeerKind.mac.rawValue,
                clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
            let recorder = EventRecorder()
            await recorder.consume(asMac.start())
            let outcome = await recorder.waitFor {
                if case .wireError = $0 { return true }
                if case .ready = $0 { return true }
                return false
            }
            await asMac.disconnect()
            return outcome
        }

        await bridge.setApproveMacPairing(false)
        guard case .wireError(let wire) = await reconnectAsMac() else {
            Issue.record("expected the promotion to be declined"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(await bridge.macPairingRequests.map(\.deviceID) == [runner.hostID])
        #expect(await store.device(runner.hostID)?.kind == .cloud)

        // Still a runner to the roster merge: an unknown Mac it names is held, not introduced.
        let introduced = DeviceIdentity()
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [MeshMember(
                deviceID: introduced.hostID, label: "Mac C", kind: .mac, capabilities: .hostAndAgents,
                staticPublicKey: introduced.staticPublicKey,
                pairedAt: Date(timeIntervalSince1970: 2_000))]),
            into: store, selfDeviceID: hostIdentity.hostID, sender: runner.hostID)
        let held = try #require(await store.device(introduced.hostID))
        #expect(held.isGuest && held.grant == nil)
        // …and naming it again as a member does not end the hold.
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [MeshMember(
                deviceID: introduced.hostID, label: "Mac C", kind: .mac, capabilities: .hostAndAgents,
                staticPublicKey: introduced.staticPublicKey,
                pairedAt: Date(timeIntervalSince1970: 2_000))]),
            into: store, selfDeviceID: hostIdentity.hostID, sender: runner.hostID)
        #expect(await store.device(introduced.hostID)?.isGuest == true)

        // Approved by the user, the runner's pin becomes a Mac.
        await bridge.setApproveMacPairing(true)
        guard case .ready = await reconnectAsMac() else {
            Issue.record("expected the approved promotion to be welcomed"); await host.stop(); return
        }
        #expect(await bridge.macPairingRequests.count == 2)
        #expect(await store.device(runner.hostID)?.kind == .mac)
        await host.stop()
    }

    /// T3-13: a hold (a grantless guest pinned from a runner's roster) is not a decision by the user. A reconnect from
    /// the held device is still refused, but a pairing with this host's code is asked about like a new device, and
    /// Member replaces the hold with a member pin. A pairing that presents another key under the held ID is refused.
    @Test func heldDevicePairingWithTheCodeIsAskedAndBecomesAMember() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let held = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: held.hostID, label: "Mac M", staticPublicKey: held.staticPublicKey,
            scope: .view, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents, trust: .guest, grant: nil))
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        func attempt(
            _ identity: DeviceIdentity, mode: SyncClient.Mode
        ) async -> SyncClient.Event {
            let (client, server) = MemoryChannel.pair()
            listener.push(server)
            let sync = SyncClient(
                channel: client, identity: identity, hostStaticKey: hostIdentity.staticPublicKey,
                mode: mode, deviceID: held.hostID, deviceLabel: "Mac M",
                deviceKind: PeerKind.mac.rawValue,
                clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
            let recorder = EventRecorder()
            await recorder.consume(sync.start())
            let outcome = await recorder.waitFor {
                switch $0 {
                case .ready, .wireError, .failed, .closed: return true
                default: return false
                }
            }
            await sync.disconnect()
            return outcome
        }

        guard case .wireError(let refused) = await attempt(held, mode: .reconnect) else {
            Issue.record("a reconnect from the held device was not refused"); await host.stop(); return
        }
        #expect(refused.message == MeshPairing.guestAwaitingConfirmationMessage)
        #expect(await bridge.inboundPairingAsks.isEmpty)

        // Another key under the held ID, with the code: refused, the hold untouched.
        let payload = await host.beginPairing()
        let impostor = await attempt(DeviceIdentity(), mode: .pair(secret: payload.pairingSecret))
        if case .ready = impostor { Issue.record("an impostor was welcomed") }
        #expect(await store.device(held.hostID)?.isGuest == true)

        // The held device itself, with the code: asked, answered Member (the fake's default).
        let again = await host.beginPairing()
        guard case .ready = await attempt(held, mode: .pair(secret: again.pairingSecret)) else {
            Issue.record("the held device's pairing was not welcomed"); await host.stop(); return
        }
        #expect(await bridge.inboundPairingAsks.map(\.deviceID) == [held.hostID])
        #expect(await bridge.inboundPairingAsks.first?.kind == .mac)
        let pinned = try #require(await store.device(held.hostID))
        #expect(pinned.isGuest == false)
        #expect(pinned.grant == nil)
        #expect(pinned.kind == .mac)
        #expect(pinned.pairedAt > Date(timeIntervalSince1970: 1_000))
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

    /// A revert/undo must reach a device that is *not* subscribed to that session — it may still
    /// hold a background copy (a peer Mac's proactive mirror, a phone's offline cache) that has to
    /// shrink to the new tip. Unlike `.events`/`.approvalRequested` (which are subscriber-scoped),
    /// `.transcriptReverted` fans out to every connection. Regression for undo not converging on
    /// devices that mirror a session without viewing it.
    @Test func transcriptRevertReachesNonSubscribers() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(sessions: [summary("s1")], snapshots: [sid: snapshot(for: "s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        // Deliberately do NOT subscribe: this connection is a background mirror holder.
        await bridge.push(.transcriptReverted(sid, throughSeq: 3, revertEpoch: 2))

        let got = await recorder.waitFor {
            if case .transcriptReverted = $0 { return true } else { return false }
        }
        guard case .transcriptReverted(let reverted) = got else {
            Issue.record("no transcriptReverted push to a non-subscriber"); return
        }
        #expect(reverted.sessionID == sid)
        #expect(reverted.throughSeq == 3)
        // The owner's post-revert epoch rides along so the receiver's (truncated) copy records
        // it and isn't re-healed as "missed this revert" on the next reconcile.
        #expect(reverted.revertEpoch == 2)
        await host.stop()
    }

    @Test func sendInputReachesHost() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.sendInput(sid, AgentInput(text: "keep going")))
        let inputs = await poll { await bridge.sentInputs }
        #expect(inputs.first?.0 == sid)
        #expect(inputs.first?.1.plainText == "keep going")
        await host.stop()
    }

    @Test func controlActionsReachHostAndGrantControlScope() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        let ready = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("no welcome"); return }
        // Default pairing now grants full control parity.
        #expect(welcome.grantedScope == .control)

        let pid = ProjectID(rawValue: "p1")
        await client.send(.startChat(StartChatRequest(projectID: pid, message: "go")))
        await client.send(.captureTodo(CaptureTodoRequest(text: "idea", projectID: pid)))
        await client.send(.dispatchTodo(TodoID(rawValue: "t1"), pid))
        await client.send(.integrate(SessionID(rawValue: "s1"), .squash))
        await client.send(.setArchived(SessionID(rawValue: "s1"), true))
        await client.send(.markSessionDone(SessionID(rawValue: "s1")))

        let chats = await poll { await bridge.startedChats }
        #expect(chats.first?.message == "go")
        #expect(await poll { await bridge.capturedTodos }.first?.text == "idea")
        #expect(await poll { await bridge.dispatchedTodos }.first?.1 == pid)
        #expect(await poll { await bridge.integrations }.first?.1 == .squash)
        #expect(await poll { await bridge.archives }.first?.1 == true)
        #expect(await poll { await bridge.markedDone }.first == SessionID(rawValue: "s1"))
        await host.stop()
    }

    @Test func genericSessionVerbsRouteToTheirDedicatedBridgeMethods() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canSkipToolCall: true, canRevertSession: true,
                canStopBackgroundWatches: true, canReleaseLocks: true),
            sessions: [summary("s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.interrupt(sid, reason: "operator requested"))
        await client.send(.skipToolCall(sid, toolCallID: "tool-7"))
        await client.send(.revert(sid, toSeq: 42))
        await client.send(.stopBackgroundWatches(sid))
        await client.send(.releaseLocks(sid))

        #expect((await poll { await bridge.interrupts }).first?.0 == sid)
        #expect((await bridge.interrupts).first?.1 == "operator requested")
        #expect((await poll { await bridge.skippedToolCalls }).first?.1 == "tool-7")
        #expect((await poll { await bridge.revertedSessions }).first?.1 == 42)
        #expect((await poll { await bridge.stoppedBackgroundWatches }).first == sid)
        #expect((await poll { await bridge.releasedLocks }).first == sid)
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

    @Test func appEventSurfacesOnTheTypedClientStream() async throws {
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canRouteAppMessages: true))
        let (host, _, _, recorder, _) = try await makePaired(
            bridge: bridge, deviceID: "event-client",
            clientCaps: WireClientCapabilities(canRouteAppMessages: true))
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        _ = await poll {
            await bridge.appEventSubscriberCount() == 1 ? [true] : []
        }

        let body = JSONValue.object(["opaque": .string("unchanged")])
        await bridge.pushAppEvent(
            SyncAppMessage(namespace: "com.example.fixture", body: body),
            to: "event-client")
        let event = await recorder.waitFor {
            if case .appEvent = $0 { return true } else { return false }
        }
        guard case .appEvent(let namespace, let receivedBody) = event else {
            Issue.record("expected app event")
            return
        }
        #expect(namespace == "com.example.fixture")
        #expect(receivedBody == body)
        await host.stop()
    }

    @Test func appNamespaceValidationIsBoundedAsWellAsCharsetChecked() {
        // The charset rule is unchanged.
        #expect(SyncAppMessage.isValidNamespace("com.example.fixture"))
        #expect(!SyncAppMessage.isValidNamespace("Com.example"))
        #expect(!SyncAppMessage.isValidNamespace("com.exámple"))
        #expect(!SyncAppMessage.isValidNamespace("single"))

        // A namespace is a dictionary key on both sides, so its size is bounded too: exactly at
        // the limit is fine, one byte past it is not.
        let limit = SyncAppMessage.namespaceByteLimit
        #expect(SyncAppMessage.isValidNamespace(
            String(repeating: "a", count: limit - 4) + ".bcd"))
        #expect(!SyncAppMessage.isValidNamespace(
            String(repeating: "a", count: limit - 3) + ".bcd"))

        let labels = SyncAppMessage.namespaceLabelLimit
        #expect(SyncAppMessage.isValidNamespace(
            (1...labels).map { "l\($0)" }.joined(separator: ".")))
        #expect(!SyncAppMessage.isValidNamespace(
            (1...(labels + 1)).map { "l\($0)" }.joined(separator: ".")))
    }

    @Test func workerSessionTreeToleratesADuplicateSessionInAPeerList() {
        let root = summary("root")
        let child = summary(
            "child", workerParentSessionID: root.sessionID, workerRootSessionID: root.sessionID)
        // The input is a wire list, not a local invariant: a duplicate must not trap the host.
        let tree = WorkerSessionTree([root, child, child])
        #expect(tree.contains(child.sessionID, inSubtreeOf: root.sessionID))
    }

    @Test func treeApprovalFanOutBuildsTheTreeOncePerBroadcast() async throws {
        let root = SessionID(rawValue: "root")
        let branches = ["branch-a", "branch-b", "branch-c"].map { SessionID(rawValue: $0) }
        let rootSummary = summary("root")
        let branchSummaries = branches.map {
            summary($0.rawValue, workerParentSessionID: root, workerRootSessionID: root)
        }
        let leafSummary = summary(
            "leaf", status: .awaitingApproval,
            workerParentSessionID: branches[0], workerRootSessionID: root)
        let all = [rootSummary] + branchSummaries + [leafSummary]
        var snapshots: [SessionID: SessionSnapshot] = [:]
        for value in all {
            snapshots[value.sessionID] = SessionSnapshot(
                summary: value, recentEvents: [], pendingApprovals: [], cursor: 1)
        }
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canServeTreeApprovals: true),
            sessions: all,
            snapshots: snapshots)
        let (host, _, client, recorder, _) = try await makePaired(
            bridge: bridge,
            clientCaps: WireClientCapabilities(canServeTreeApprovals: true))
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        for branch in branches {
            await client.send(.subscribe(Subscribe(
                sessionID: branch, sinceSeq: nil, verbosity: .full)))
            _ = await recorder.waitFor {
                if case .snapshot = $0 { return true } else { return false }
            }
        }

        // Three subscriptions on one connection, one approval to fan out.
        let baseline = await bridge.sessionSummariesCalls
        let request = ApprovalRequest(
            id: ApprovalID(rawValue: "leaf-approval"),
            sessionID: SessionID(rawValue: "leaf"),
            toolCallID: nil, toolName: "Write", input: .object([:]),
            title: "Leaf", risk: .write, createdAt: Date(timeIntervalSince1970: 4))
        await bridge.push(.approvalRequested(request))
        _ = await recorder.waitFor {
            if case .approvalRequested(let value) = $0 { return value.id == request.id }
            return false
        }

        // One tree per broadcast, not one per subscription.
        #expect(await bridge.sessionSummariesCalls - baseline == 1)
        await host.stop()
    }

    @Test func queuedStatusDownConversionIsConnectionLocal() async throws {
        let queuedID = SessionID(rawValue: "queued")
        let queuedSummary = summary("queued", status: .queued)
        let runningSummary = summary("queued", status: .running)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canServeUnifiedProjection: true),
            sessions: [queuedSummary],
            snapshots: [queuedID: SessionSnapshot(
                summary: queuedSummary, recentEvents: [], pendingApprovals: [], cursor: 0)])
        let hostIdentity = DeviceIdentity()
        let host = SyncHost(identity: hostIdentity, bridge: bridge)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let (legacyChannel, legacyServer) = MemoryChannel.pair()
        listener.push(legacyServer)
        let legacyPairing = await host.beginPairing()
        let legacyClient = SyncClient(
            channel: legacyChannel, identity: DeviceIdentity(),
            hostStaticKey: legacyPairing.hostStaticKey,
            mode: .pair(secret: legacyPairing.pairingSecret),
            deviceID: "legacy", deviceLabel: "Legacy",
            clientCaps: WireClientCapabilities(canServeUnifiedProjection: false))
        let legacyRecorder = EventRecorder()
        await legacyRecorder.consume(legacyClient.start())
        _ = await legacyRecorder.waitFor {
            if case .ready = $0 { return true } else { return false }
        }

        let (capableChannel, capableServer) = MemoryChannel.pair()
        listener.push(capableServer)
        let capablePairing = await host.beginPairing()
        let capableClient = SyncClient(
            channel: capableChannel, identity: DeviceIdentity(),
            hostStaticKey: capablePairing.hostStaticKey,
            mode: .pair(secret: capablePairing.pairingSecret),
            deviceID: "capable", deviceLabel: "Capable",
            clientCaps: WireClientCapabilities(canServeUnifiedProjection: true))
        let capableRecorder = EventRecorder()
        await capableRecorder.consume(capableClient.start())
        _ = await capableRecorder.waitFor {
            if case .ready = $0 { return true } else { return false }
        }

        await legacyClient.send(.listSessions)
        await capableClient.send(.listSessions)
        let legacyList = await legacyRecorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        let capableList = await capableRecorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        guard case .sessionList(let legacySessions) = legacyList,
              case .sessionList(let capableSessions) = capableList
        else {
            Issue.record("expected both session lists")
            return
        }
        #expect(legacySessions.first == runningSummary)
        #expect(capableSessions.first == queuedSummary)

        await legacyClient.send(.subscribe(Subscribe(
            sessionID: queuedID, sinceSeq: nil, verbosity: .full)))
        await capableClient.send(.subscribe(Subscribe(
            sessionID: queuedID, sinceSeq: nil, verbosity: .full)))
        let legacySnapshotEvent = await legacyRecorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        let capableSnapshotEvent = await capableRecorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        guard case .snapshot(let legacySnapshot) = legacySnapshotEvent,
              case .snapshot(let capableSnapshot) = capableSnapshotEvent
        else {
            Issue.record("expected both snapshots")
            return
        }
        #expect(legacySnapshot.summary == runningSummary)
        #expect(capableSnapshot.summary == queuedSummary)

        await bridge.push(.sessionUpdated(queuedSummary))
        let legacyUpdateEvent = await legacyRecorder.waitFor {
            if case .sessionUpdated = $0 { return true } else { return false }
        }
        let capableUpdateEvent = await capableRecorder.waitFor {
            if case .sessionUpdated = $0 { return true } else { return false }
        }
        guard case .sessionUpdated(let legacyUpdate) = legacyUpdateEvent,
              case .sessionUpdated(let capableUpdate) = capableUpdateEvent
        else {
            Issue.record("expected both live updates")
            return
        }
        #expect(legacyUpdate == runningSummary)
        #expect(capableUpdate == queuedSummary)
        await host.stop()
    }

    @Test func treeApprovalsMatchSupervisorWorkerAndBothWithoutDuplicateFrames() async throws {
        let supervisor = SessionID(rawValue: "supervisor")
        let worker = SessionID(rawValue: "worker")
        let own = ApprovalRequest(
            id: ApprovalID(rawValue: "approval-supervisor"), sessionID: supervisor,
            toolCallID: nil, toolName: "Read", input: .object([:]),
            title: "Supervisor", risk: .readOnly,
            createdAt: Date(timeIntervalSince1970: 1))
        let child = ApprovalRequest(
            id: ApprovalID(rawValue: "approval-worker"), sessionID: worker,
            toolCallID: "tool-worker", toolName: "Write", input: .object([:]),
            title: "Worker", risk: .write,
            createdAt: Date(timeIntervalSince1970: 2))
        let supervisorSummary = summary("supervisor", status: .awaitingApproval)
        let workerSummary = summary(
            "worker", status: .awaitingApproval,
            workerParentSessionID: supervisor, workerRootSessionID: supervisor)
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canServeTreeApprovals: true),
            sessions: [supervisorSummary, workerSummary],
            snapshots: [
                supervisor: SessionSnapshot(
                    summary: supervisorSummary, recentEvents: [],
                    pendingApprovals: [own], cursor: 1),
                worker: SessionSnapshot(
                    summary: workerSummary, recentEvents: [],
                    pendingApprovals: [child], cursor: 1),
            ])
        let (host, _, client, recorder, _) = try await makePaired(
            bridge: bridge,
            clientCaps: WireClientCapabilities(canServeTreeApprovals: true))
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.subscribe(Subscribe(
            sessionID: supervisor, sinceSeq: nil, verbosity: .full)))
        let initial = await recorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        guard case .snapshot(let snapshot) = initial else {
            Issue.record("expected tree snapshot")
            return
        }
        #expect(snapshot.treePendingApprovals?.map(\.id) == [own.id, child.id])

        let supervisorOnly = ApprovalRequest(
            id: ApprovalID(rawValue: "live-supervisor"), sessionID: worker,
            toolCallID: nil, toolName: "Write", input: .object([:]),
            title: "Supervisor subscription", risk: .write,
            createdAt: Date(timeIntervalSince1970: 3))
        await bridge.push(.approvalRequested(supervisorOnly))
        _ = await recorder.waitFor {
            if case .approvalRequested(let value) = $0 { return value.id == supervisorOnly.id }
            return false
        }

        await client.send(.unsubscribe(supervisor))
        await client.send(.subscribe(Subscribe(
            sessionID: worker, sinceSeq: nil, verbosity: .full)))
        _ = await recorder.waitFor { if case .snapshot = $0 { return true } else { return false } }
        let workerOnly = ApprovalRequest(
            id: ApprovalID(rawValue: "live-worker"), sessionID: worker,
            toolCallID: nil, toolName: "Write", input: .object([:]),
            title: "Worker subscription", risk: .write,
            createdAt: Date(timeIntervalSince1970: 4))
        await bridge.push(.approvalRequested(workerOnly))
        _ = await recorder.waitFor {
            if case .approvalRequested(let value) = $0 { return value.id == workerOnly.id }
            return false
        }

        await client.send(.subscribe(Subscribe(
            sessionID: supervisor, sinceSeq: nil, verbosity: .full)))
        _ = await recorder.waitFor { if case .snapshot = $0 { return true } else { return false } }
        let both = ApprovalRequest(
            id: ApprovalID(rawValue: "live-both"), sessionID: worker,
            toolCallID: nil, toolName: "Write", input: .object([:]),
            title: "Both subscriptions", risk: .write,
            createdAt: Date(timeIntervalSince1970: 5))
        await bridge.push(.approvalRequested(both))
        _ = await recorder.waitFor {
            if case .approvalRequested(let value) = $0 { return value.id == both.id }
            return false
        }
        await bridge.push(.sessionUpdated(workerSummary))
        _ = await recorder.waitFor {
            if case .sessionUpdated = $0 { return true } else { return false }
        }
        #expect(await recorder.hasBuffered {
            if case .approvalRequested(let value) = $0 { return value.id == both.id }
            return false
        } == false)

        await client.send(.approvalRespond(child.id, .deny(reason: "owner decides")))
        let resolved = await poll { await bridge.resolvedOwnedApprovals }
        #expect(resolved.first?.0 == child.id)
        #expect(await bridge.respondedApprovals.isEmpty)
        await host.stop()
    }

    @Test func welcomeCarriesModelCatalog() async throws {
        let catalog = WireModelCatalog(
            groups: [[WireModelCatalog.Model(
                sku: "claude-opus-4-8", displayName: "Opus 4.8", backend: .claudeCode,
                contextBadge: "256K", contextWindow: 256_000, efforts: ["low", "high"],
                effortNoun: "Effort")]],
            effortDisplayNames: ["orchestra": "Orchestra"], orchestraSentinel: "orchestra",
            orchestraRequiresControlNote: "Requires Nucleic Control",
            fallbackModel: "claude-opus-4-8", fallbackEffort: "high")
        let bridge = FakeSyncBridge(modelCatalog: catalog, sessions: [summary("s1")])
        let (host, _, _, recorder, _) = try await makePaired(bridge: bridge)

        let ready = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        guard case .ready(let welcome) = ready else { Issue.record("no welcome"); return }
        #expect(welcome.modelCatalog == catalog)
        #expect(welcome.modelCatalog.efforts(forModel: "claude-opus-4-8") == ["low", "high"])
        await host.stop()
    }

    @Test func midSessionSettersReachHost() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.setSessionModel(sid, "claude-sonnet-4-6"))
        await client.send(.setSessionEffort(sid, "xhigh"))
        await client.send(.setSessionAuto(sid, true))
        await client.send(.setSessionAutoShip(sid, true))
        await client.send(.setSessionShipBranch(sid, "main"))
        let queuedID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        await client.send(.cancelQueuedMessage(sid, queuedID))

        #expect(await poll { await bridge.sessionModels }.first?.1 == "claude-sonnet-4-6")
        #expect(await poll { await bridge.sessionEfforts }.first?.1 == "xhigh")
        #expect(await poll { await bridge.sessionAutos }.first?.1 == true)
        #expect(await poll { await bridge.sessionAutoShips }.first?.1 == true)
        #expect(await poll { await bridge.sessionShipBranches }.first?.1 == "main")
        #expect(await poll { await bridge.cancelledQueued }.first?.1 == queuedID)
        await host.stop()
    }

    @Test func dashboardRequestReturnsSnapshot() async throws {
        let bridge = FakeSyncBridge(sessions: [summary("s1")])
        let snapshot = DashboardSnapshot(
            counts: DashboardCounts(projects: 1, chats: 1, activeChats: 1, messages: 3, activeDays: 1),
            activity: [], projects: [], todos: [])
        await bridge.setDashboard(snapshot)
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.listDashboard)
        let got = await recorder.waitFor { if case .dashboard = $0 { return true } else { return false } }
        guard case .dashboard(let d) = got else { Issue.record("no dashboard"); return }
        #expect(d.counts.messages == 3)
        await host.stop()
    }

    @Test func lostApprovalRaceReturnsError() async throws {
        let sid = SessionID(rawValue: "s1")
        let bridge = FakeSyncBridge(sessions: [summary("s1")], snapshots: [sid: snapshot(for: "s1")])
        await bridge.setFailApproval(WireError(code: .alreadyResolved, message: "already answered on Mac", sessionID: sid))
        let (host, _, client, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        await client.send(.approvalRespond(ApprovalID(rawValue: "a1"), .allow()))
        let err = await recorder.waitFor { if case .wireError = $0 { return true } else { return false } }
        guard case .wireError(let wire) = err else { Issue.record("no error"); return }
        #expect(wire.code == .alreadyResolved)
        await host.stop()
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

    @Test func markedCodeNeverCarriesAGrant() async throws {
        let rig = try await makeRig()
        let payload = await rig.host.beginPairing(localRenderer: true)
        let renderer = DeviceIdentity()

        let outcome = await join(
            rig, payload, identity: renderer, requestedGrants: [.meshView, .meshDispatch])
        guard case .wireError(let wire) = outcome else {
            Issue.record("a hello that requested grants over the local renderer code was not refused: \(outcome)")
            await rig.host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(await rig.store.all().isEmpty)
        #expect(await rig.bridge.inboundPairingAsks.isEmpty)
        // A refusal consumes nothing: the code is still the live, marked one, and the same renderer
        // pairing again without grants is welcomed as a member.
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret))
        let retry = await join(rig, payload, identity: renderer)
        guard case .ready(let welcome) = retry else {
            Issue.record("a grantless retry was not welcomed: \(retry)")
            await rig.host.stop(); return
        }
        #expect(welcome.grant == nil)
        #expect(await rig.store.device(renderer.hostID)?.isGuest == false)
        #expect(await rig.bridge.inboundPairingAsks.isEmpty)
        await rig.host.stop()
    }

    @Test func unmarkedCodeStillAsks() async throws {
        let rig = try await makeRig()
        await rig.bridge.setApproveMacPairing(false)
        let payload = await rig.host.beginPairing()
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret) == false)

        // Over the loopback, as the renderer's would be: the address alone grants nothing.
        let outcome = await join(rig, payload)
        guard case .wireError(let wire) = outcome else {
            Issue.record("a declined pairing was welcomed: \(outcome)")
            await rig.host.stop(); return
        }
        #expect(wire.message == MeshPairing.declinedMessage)
        #expect(await rig.bridge.inboundPairingAsks.count == 1)
        #expect(await rig.store.all().isEmpty)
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

    @Test func loopbackPeerAddressesAreRecognisedStrictly() {
        let loopback = [
            "127.0.0.1:51900", "127.255.0.3:1", "[::1]:51900", "::1:51900", "[0:0:0:0:0:0:0:1]:9",
            "[::ffff:127.0.0.1]:51900", "::ffff:127.0.0.1:51900", "[::1%lo0]:51900",
            // SwiftNIO's rendering of an accepted socket's address (the Windows host daemon's loopback listener).
            "[IPv4]127.0.0.1:51900", "[IPv4]127.5.5.5:1", "[IPv4]127.0.0.1:65535", "[IPv6]::1:51900",
            "[IPv6]0:0:0:0:0:0:0:1:9", "[IPv6]::ffff:127.0.0.1:51900", "[IPv6]::FFFF:127.0.0.1:51900",
        ]
        for text in loopback {
            #expect(ConnectionHandler.isLoopbackPeer(text, transport: .lan), "\(text)")
            #expect(ConnectionHandler.isLoopbackPeer(text, transport: nil), "\(text)")
            #expect(!ConnectionHandler.isLoopbackPeer(text, transport: .relay), "\(text)")
            #expect(!ConnectionHandler.isLoopbackPeer(text, transport: .tailnet), "\(text)")
        }
        let other = [
            "", "lan", "relay", "localhost:51900", "127.0.0.1", "128.0.0.1:1", "10.0.0.1:1",
            "192.168.1.5:51900", "127.0.0:1", "127.0.0.1.5:1", "127.0.0.256:1", "1270.0.0.1:1",
            "[::2]:1", "[::1", "[fe80::1%en0]:1", "[::ffff:10.0.0.1]:1", "100.64.0.1:1",
            // NIO's tagged forms, strictly: a LAN or public address, a host-named form, a Unix socket, an unknown tag,
            // a missing, empty, non-numeric or out-of-range port, a scope, and trailing text.
            "[IPv4]192.168.1.5:51900", "[IPv4]8.8.8.8:53", "[IPv4]128.0.0.1:1", "[IPv6]::2:1",
            "[IPv6]::ffff:10.0.0.1:1", "[IPv6]fe80::1:1", "[IPv4]localhost/127.0.0.1:51900",
            "[IPv6]localhost/::1:51900", "[UDS]/tmp/nucleic.sock", "[UDS]", "[IPv5]127.0.0.1:1",
            "[ipv4]127.0.0.1:1", "[IPv4]127.0.0.1", "[IPv4]127.0.0.1:", "[IPv4]127.0.0.1:port",
            "[IPv4]127.0.0.1:65536", "[IPv4]127.0.0.1:123456", "[IPv4]127.0.0.1:-1", "[IPv4]127.0.0.1:51900 ",
            "[IPv4]127.0.0.1:51900x", "[IPv4]127.0.0.1:51900/extra", "[IPv4]:51900", "[IPv6]::1%lo0:51900",
            "[IPv4]127.0.0.1:1:2", "[IPv4] 127.0.0.1:1", "[IPv4][IPv4]127.0.0.1:1", "[IPv6][::1]:51900",
        ]
        for text in other {
            #expect(!ConnectionHandler.isLoopbackPeer(text, transport: .lan), "\(text)")
        }
        // NIO's forms are never loopback off the LAN transport either.
        for text in ["[IPv4]127.0.0.1:51900", "[IPv6]::1:51900"] {
            #expect(!ConnectionHandler.isLoopbackPeer(text, transport: .relay), "\(text)")
            #expect(!ConnectionHandler.isLoopbackPeer(text, transport: .tailnet), "\(text)")
        }
    }

    #if canImport(NIOCore)
    /// The form the Windows host daemon's listener actually reports: `String(describing: channel.remoteAddress)` of an
    /// accepted socket, which is NIO's `[IPv4]…`/`[IPv6]…` description. Built here from real `SocketAddress` values, so a
    /// change in NIO's rendering fails this test rather than the renderer's pairing.
    @Test func nioDescribedSocketAddressesAreRecognised() throws {
        let loopback: [(String, Int)] = [("127.0.0.1", 51900), ("127.5.5.5", 1), ("::1", 51900), ("::ffff:127.0.0.1", 9)]
        for (ip, port) in loopback {
            let described = String(describing: try SocketAddress(ipAddress: ip, port: port))
            #expect(described.hasPrefix("[IPv"), "\(described)")
            #expect(ConnectionHandler.isLoopbackPeer(described, transport: .lan), "\(described)")
            #expect(ConnectionHandler.isLoopbackPeer(described, transport: nil), "\(described)")
            #expect(!ConnectionHandler.isLoopbackPeer(described, transport: .relay), "\(described)")
        }
        let other: [(String, Int)] = [("192.168.1.5", 51900), ("10.0.0.1", 1), ("8.8.8.8", 53), ("2001:db8::1", 1)]
        for (ip, port) in other {
            let described = String(describing: try SocketAddress(ipAddress: ip, port: port))
            #expect(!ConnectionHandler.isLoopbackPeer(described, transport: .lan), "\(described)")
        }
        #if !os(Windows)
        let unix = String(describing: try SocketAddress(unixDomainSocketPath: "/tmp/nucleic-renderer.sock"))
        #expect(!ConnectionHandler.isLoopbackPeer(unix, transport: .lan), "\(unix)")
        #endif
    }
    #endif

    /// The listener's real form end to end: a first pairing with the marked code from a peer NIO describes as loopback is
    /// pinned as a member without asking.
    @Test func markedCodeFromANIODescribedLoopbackPeerPinsAMember() async throws {
        for peer in ["[IPv4]127.0.0.1:51900", "[IPv6]::1:51900", "[IPv6]::ffff:127.0.0.1:51900"] {
            let rig = try await makeRig()
            let payload = await rig.host.beginPairing(localRenderer: true)
            let renderer = DeviceIdentity()
            let outcome = await join(rig, payload, identity: renderer, peer: peer)
            guard case .ready(let welcome) = outcome else {
                Issue.record("\(peer): the local renderer was not welcomed: \(outcome)")
                await rig.host.stop(); continue
            }
            #expect(welcome.grant == nil, "\(peer)")
            #expect(await rig.bridge.inboundPairingAsks.isEmpty, "\(peer)")
            #expect(await rig.store.device(renderer.hostID)?.isGuest == false, "\(peer)")
            #expect(await rig.host.activePairingSecret() == nil, "\(peer)")
            await rig.host.stop()
        }
    }

    /// A joiner declaring a kind that owns sessions (`mac`, `cloud`) or a `headless` node is not a renderer: over the
    /// marked code and the loopback it is asked about like any other first pairing, never pinned without a sheet, and the
    /// code is not consumed by a declined ask. Approved, it is what the user chose.
    @Test func aSessionOwningKindOverTheMarkedCodeIsAsked() async throws {
        let rig = try await makeRig()
        await rig.bridge.setApproveMacPairing(false)
        let payload = await rig.host.beginPairing(localRenderer: true)
        for kind in ["mac", "cloud", "headless"] {
            let before = await rig.bridge.inboundPairingAsks.count
            let outcome = await join(rig, payload, peer: "[IPv4]127.0.0.1:51900", kind: kind)
            guard case .wireError(let wire) = outcome else {
                Issue.record("\(kind) over the local renderer code was welcomed without asking: \(outcome)")
                continue
            }
            #expect(wire.message == MeshPairing.declinedMessage, "\(kind)")
            #expect(await rig.bridge.inboundPairingAsks.count == before + 1, "\(kind)")
            #expect(await rig.bridge.inboundPairingAsks.last?.kind.rawValue == kind, "\(kind)")
            #expect(await rig.store.all().isEmpty, "\(kind)")
            #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret), "\(kind)")
        }

        await rig.bridge.setApproveMacPairing(true)
        let mac = DeviceIdentity()
        let approved = await join(rig, payload, identity: mac, kind: "mac")
        guard case .ready = approved else {
            Issue.record("an approved mac was not welcomed: \(approved)"); await rig.host.stop(); return
        }
        #expect(await rig.bridge.inboundPairingAsks.count == 4)
        #expect(await rig.store.device(mac.hostID)?.kind == .mac)

        // The renderer's own kind is still pinned without a sheet.
        let renderer = DeviceIdentity()
        let rendererPayload = await rig.host.beginPairing(localRenderer: true)
        guard case .ready = await join(rig, rendererPayload, identity: renderer) else {
            Issue.record("the renderer was not welcomed after the refusals"); await rig.host.stop(); return
        }
        #expect(await rig.bridge.inboundPairingAsks.count == 4)
        await rig.host.stop()
    }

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

    @Test func theMarkDoesNotSurviveCancellation() async throws {
        let rig = try await makeRig()
        let payload = await rig.host.beginPairing(localRenderer: true)
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret))
        await rig.host.cancelPairing()
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret) == false)
        #expect(await rig.host.activePairingSecret() == nil)

        // Nor does it come back with the next, unmarked window.
        let next = await rig.host.beginPairing()
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret) == false)
        #expect(await rig.host.isLocalRendererSecret(next.pairingSecret) == false)
        await rig.host.stop()
    }

    @Test func theMarkDoesNotSurviveStop() async throws {
        let rig = try await makeRig()
        let payload = await rig.host.beginPairing(localRenderer: true)
        await rig.host.stop()
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret) == false)
        #expect(await rig.host.activePairingSecret() == nil)
    }

    @Test func aLaterBeginPairingWithoutTheFlagReplacesTheMark() async throws {
        let rig = try await makeRig()
        await rig.bridge.setApproveMacPairing(false)
        let marked = await rig.host.beginPairing(localRenderer: true)
        let replacement = await rig.host.beginPairing()
        #expect(replacement.pairingSecret != marked.pairingSecret)
        #expect(await rig.host.isLocalRendererSecret(marked.pairingSecret) == false)
        #expect(await rig.host.isLocalRendererSecret(replacement.pairingSecret) == false)

        // A joiner holding the new code, over the loopback, is asked like anyone else.
        let outcome = await join(rig, replacement)
        guard case .wireError(let wire) = outcome else {
            Issue.record("an unmarked code over loopback was welcomed: \(outcome)"); await rig.host.stop(); return
        }
        #expect(wire.message == MeshPairing.declinedMessage)
        #expect(await rig.bridge.inboundPairingAsks.count == 1)
        #expect(await rig.store.all().isEmpty)

        // And the other way round: a marked window replaces an unmarked one and is the only marked secret.
        let unmarked = await rig.host.beginPairing()
        let remarked = await rig.host.beginPairing(localRenderer: true)
        #expect(await rig.host.isLocalRendererSecret(unmarked.pairingSecret) == false)
        #expect(await rig.host.isLocalRendererSecret(remarked.pairingSecret))
        await rig.host.stop()
    }

    /// A held device (a grantless guest, pinned from a roster) pairing again is asked about like a new device (T3-13): the
    /// marked code does not skip that. Declined, it stays held and the code is not consumed; approved, it becomes what
    /// the user chose.
    @Test func aHeldDeviceUsingTheMarkedCodeIsStillAsked() async throws {
        let hostIdentity = DeviceIdentity()
        let held = DeviceIdentity()
        let seed = PairedDevice(
            deviceID: held.hostID, label: "Held", staticPublicKey: held.staticPublicKey,
            scope: .view, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .headless,
            trust: .guest, grant: nil)
        let rig = try await makeRig(seed: [seed], hostIdentity: hostIdentity)
        await rig.bridge.setApproveMacPairing(false)
        let payload = await rig.host.beginPairing(localRenderer: true)

        let declined = await join(rig, payload, identity: held)
        guard case .wireError(let wire) = declined else {
            Issue.record("a held device was welcomed over the marked code: \(declined)")
            await rig.host.stop(); return
        }
        #expect(wire.message == MeshPairing.declinedMessage)
        #expect(await rig.bridge.inboundPairingAsks.count == 1)
        let stillHeld = try #require(await rig.store.device(held.hostID))
        #expect(stillHeld.isGuest)
        #expect(stillHeld.grant == nil)
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret))

        // Approved by the user, it is a member by the user's answer, with the ask recorded.
        await rig.bridge.setApproveMacPairing(true)
        let approved = await join(rig, payload, identity: held)
        guard case .ready = approved else {
            Issue.record("an approved held device was not welcomed: \(approved)")
            await rig.host.stop(); return
        }
        #expect(await rig.bridge.inboundPairingAsks.count == 2)
        #expect(await rig.store.device(held.hostID)?.isGuest == false)
        await rig.host.stop()
    }

    /// A guest pinned with a grant that presents the marked code is served as the guest it is, under the grant its pin
    /// carries (the reconnect rules of `helloWelcome`: its key must be the pinned one, its declared kind counts for
    /// nothing). It is never made a member, never asked about, and the code is not consumed.
    @Test func aGuestUsingTheMarkedCodeStaysAGuest() async throws {
        let hostIdentity = DeviceIdentity()
        let guest = DeviceIdentity()
        let grant = try GuestGrant.issue(
            to: guest.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: ["all"]),
            revision: 1, grantedAtMilliseconds: 1_000, by: hostIdentity)
        let seed = PairedDevice(
            deviceID: guest.hostID, label: "Guest", staticPublicKey: guest.staticPublicKey,
            scope: .view, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .headless,
            trust: .guest, grant: grant)
        let rig = try await makeRig(seed: [seed], hostIdentity: hostIdentity)
        let payload = await rig.host.beginPairing(localRenderer: true)

        let outcome = await join(rig, payload, identity: guest)
        guard case .ready(let welcome) = outcome else {
            Issue.record("a pinned guest was not welcomed under its grant: \(outcome)")
            await rig.host.stop(); return
        }
        #expect(welcome.grant == grant)
        #expect(welcome.grantedScope == .view)
        #expect(await rig.bridge.inboundPairingAsks.isEmpty)
        let pinned = try #require(await rig.store.device(guest.hostID))
        #expect(pinned.isGuest)
        #expect(pinned.grant == grant)
        #expect(pinned.kind == .headless)
        #expect(await rig.host.isLocalRendererSecret(payload.pairingSecret))

        // A different key claiming the guest's device ID is refused, marked code or not.
        let impostor = DeviceIdentity()
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        rig.listener.push(PeerAddressChannel(serverChannel, peer: "127.0.0.1:50400", transport: .lan))
        let client = SyncClient(
            channel: clientChannel, identity: impostor, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: guest.hostID,
            deviceLabel: "Evil", scopeClaim: .control, deviceKind: "windows")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let refused = await recorder.waitFor { self.isOutcome($0) }
        guard case .wireError(let wire) = refused else {
            Issue.record("an impostor of a pinned guest was not refused: \(refused)")
            await rig.host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(await rig.store.device(guest.hostID)?.staticPublicKey == guest.staticPublicKey)
        await rig.host.stop()
    }
}

/// A punch token is the peer's own, stamped on every probe and RUDP datagram, and must be `PunchWire.tokenLength` (16)
/// bytes. Any connected device can send a `directOffer`, a guest included; before the check, an offer with another
/// length reached `PunchWire.encode`'s precondition through the host's punch engine and killed the process. Now the offer
/// is declined before anything is punched, the connection stays up, and a `directSelect` that follows finds no attempt
/// (a select carries no token: it names one of the host's own candidates).
@Suite struct DirectOfferTokenTests {
    static let badLengths = [0, 15, 17, 4096]

    private struct Connected {
        let host: SyncHost
        let client: SyncClient
        let recorder: EventRecorder
    }

    /// A paired device reconnecting over a relay-tagged channel (so the host wraps it in its multipath mux), both ends
    /// advertising `canDirectConnect` and the host's direct path on: everything the offer path checks before the token.
    private func connect(guest: Bool) async throws -> Connected {
        let hostIdentity = DeviceIdentity()
        let device = DeviceIdentity()
        var grant: GuestGrant?
        if guest {
            grant = try GuestGrant.issue(
                to: device.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: ["all"]),
                revision: 1, grantedAtMilliseconds: 1_000, by: hostIdentity)
        }
        let pin = PairedDevice(
            deviceID: device.hostID, label: guest ? "Guest" : "Member", staticPublicKey: device.staticPublicKey,
            scope: guest ? .view : .control, pairedAt: Date(timeIntervalSince1970: 1_000),
            kind: guest ? .headless : .mac, trust: guest ? .guest : nil, grant: grant)
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [.session, .toolName], canDirectConnect: true))
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(seed: [pin]),
            directPathEnabled: true)
        let listener = ManualListener()
        try await host.start(listener: listener)
        let (clientChannel, serverChannel) = MemoryChannel.pair(transport: .relay)
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: device, hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: device.hostID, deviceLabel: guest ? "Guest" : "Member",
            clientCaps: WireClientCapabilities(mesh: 1, canDirectConnect: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let ready = await recorder.waitFor {
            switch $0 {
            case .ready, .wireError, .failed, .closed: true
            default: false
            }
        }
        guard case .ready(let welcome) = ready else {
            Issue.record("the \(guest ? "guest" : "member") was not welcomed: \(ready)")
            throw CancellationError()
        }
        #expect(welcome.capabilities.canDirectConnect)
        #expect((welcome.grant != nil) == guest)
        return Connected(host: host, client: client, recorder: recorder)
    }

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

    @Test(arguments: [false, true])
    func anOfferWithATokenOfTheWrongLengthIsDeclinedAndTheConnectionLives(guest: Bool) async throws {
        let connected = try await connect(guest: guest)
        for length in Self.badLengths {
            let offer = DirectPunchOffer(
                candidates: [DirectCandidate(kind: .local, ip: "127.0.0.1", port: 9)], natClass: .cone,
                token: Data(repeating: 0xA5, count: length))
            await connected.client.send(.directOffer(offer))
            #expect(await decline(connected.recorder) == "malformed direct offer", "token of \(length) bytes")

            // No attempt was registered, so a select is declined too, and nothing is punched.
            await connected.client.send(.directSelect(DirectSelect(ip: "127.0.0.1", port: 9)))
            #expect(await decline(connected.recorder) == "no direct attempt in flight", "select after \(length)")

            // The connection is still served.
            await connected.client.send(.listSessions)
            let list = await connected.recorder.waitFor {
                switch $0 {
                case .sessionList, .closed, .failed: true
                default: false
                }
            }
            guard case .sessionList = list else {
                Issue.record("the connection did not survive a \(length)-byte token: \(list)"); break
            }
        }
        #expect(await connected.host.connectedDeviceIDs().count == 1)
        await connected.host.stop()
    }

    @Test func theEncodersRefuseATokenOfTheWrongLengthWithoutTrapping() {
        for length in Self.badLengths {
            let token = Data(repeating: 0x5A, count: length)
            #expect(PunchWire.datagram(.punch, token: token) == nil, "\(length)")
            #expect(PunchWire.encode(.punch, token: token).isEmpty, "\(length)")
            #expect(PunchWire.decode(PunchWire.encode(.ack, token: token)) == nil, "\(length)")
            // A session holding such a token sends nothing, where its first tick trapped.
            var session = PunchSession(
                localToken: PunchWire.makeToken(), remoteToken: token,
                remoteCandidates: [DirectCandidate(kind: .local, ip: "127.0.0.1", port: 9)])
            #expect(session.handle(.tick).isEmpty, "\(length)")
        }
        let good = PunchWire.makeToken()
        #expect(PunchWire.datagram(.punch, token: good)?.count == PunchWire.datagramLength)
        #expect(PunchWire.encode(.punch, token: good) == PunchWire.datagram(.punch, token: good))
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

    @Test func aRealPreambleIsFarBelowTheCap() throws {
        let hostID = DeviceIdentity().hostID
        for mode in [HandshakeMode.pair, .reconnect] {
            for version in [SyncProtocol.legacyVersion, SyncProtocol.version] {
                let size = try CBOREncoder().encode(
                    HandshakePreamble(protocolVersion: version, mode: mode, deviceID: hostID)).count
                #expect(size <= 108, "\(mode) v\(version): \(size)")
                #expect(size * 32 < ConnectionHandler.maximumPreambleBytes)
            }
        }
    }

    @Test func aPreambleAtTheCapConnects() async throws {
        let (outcome, host) = try await reconnect(preambleBytes: ConnectionHandler.maximumPreambleBytes)
        if case .ready = outcome {} else { Issue.record("a preamble at the cap was refused: \(outcome)") }
        await host.stop()
    }

    @Test func aPreambleOneByteOverTheCapIsRefused() async throws {
        let (outcome, host) = try await reconnect(preambleBytes: ConnectionHandler.maximumPreambleBytes + 1)
        if case .ready = outcome { Issue.record("a preamble over the cap was decoded and welcomed") }
        #expect(await host.connectedDeviceIDs().isEmpty)
        await host.stop()
    }
}
