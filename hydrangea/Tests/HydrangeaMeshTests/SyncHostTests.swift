import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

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

    @Test func phonePairingSkipsTheMacConfirm() async throws {
        let bridge = FakeSyncBridge()
        await bridge.setApproveMacPairing(false)  // would fail a Mac; phones must not care
        let (host, _, _, recorder, _) = try await makePaired(bridge: bridge)
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        #expect(await bridge.macPairingRequests.isEmpty)
        #expect(await host.pairedDevices().count == 1)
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

        // Pair as a plain phone (no confirm, granted control).
        let (c1, s1) = MemoryChannel.pair()
        listener.push(s1)
        let payload = await host.beginPairing()
        let phone = SyncClient(
            channel: c1, identity: peer, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "dev", deviceLabel: "iPhone")
        let rec1 = EventRecorder()
        await rec1.consume(phone.start())
        _ = await rec1.waitFor { if case .ready = $0 { return true } else { return false } }
        #expect(await bridge.macPairingRequests.isEmpty)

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
        #expect(await bridge.macPairingRequests.first?.deviceID == "dev")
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
