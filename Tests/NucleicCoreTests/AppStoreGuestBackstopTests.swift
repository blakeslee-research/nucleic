import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy plan §7.1.2 table F, the app's sender backstops (T3 review, item 4). Every
/// sender-attributed entry point is driven through the store itself with three senders: a guest
/// (declaring `mac`, the kind most sites would otherwise accept), a device with no pin, and a
/// member as the control. One rule throughout (`AppStore.senderPinStanding`): a member passes; a
/// guest is refused and logged with G2; an unknown sender is refused and logged as unknown, never
/// as a guest. The pins reach `pairedDevices` through the store's real fold; the last suite runs
/// a sync server, where the authoritative paired-device store is read instead.
@MainActor
@Suite(
    "AppStore guest backstops", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreGuestBackstopTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    enum Sender: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case guest, unknown, member

        var deviceID: String {
            switch self {
            case .guest: "guest-mac"
            case .unknown: "nobody-1"
            case .member: "member-mac"
            }
        }

        var testDescription: String { rawValue }
    }

    private static let guestRefusal = "not available to guests on this build"
    private static let guestStartRefusal = "guest starts are not accepted on this build"

    private static func pin(
        _ deviceID: String, kind: PeerKind, trust: DeviceTrust? = nil, grant: GuestGrant? = nil
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: deviceID, label: "\(deviceID) label",
            staticPublicKey: Data(repeating: 0x2a, count: 32), scope: .control,
            pairedAt: at, kind: kind, capabilities: .hostAndAgents, wireObservation: nil,
            trust: trust, grant: grant)
    }

    /// A fixture whose store holds a member Mac and a guest declaring `mac`, folded in by the
    /// store's own fold. No server runs, so the projection is the only copy of the pins.
    private func pinnedFixture() async throws -> AppStoreHydrangeaFixture {
        let fixture = try await AppStoreHydrangeaFixture()
        let grant = GuestGrant(
            deviceID: Sender.guest.deviceID, grants: [.meshView, .meshDispatch],
            projects: [GuestGrant.allProjects], revision: 1, grantedBy: "mac-granter",
            grantedAtMilliseconds: 1_800_000_000_000)
        await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin(Sender.member.deviceID, kind: .mac),
            Self.pin(Sender.guest.deviceID, kind: .mac, trust: .guest, grant: grant),
        ]))
        return fixture
    }

    /// The sender's refusal line was logged exactly as the rule says, and no other: a guest's is
    /// G2, an unknown sender's says unknown, a member's is absent.
    private func expectRefusalLogged(
        _ store: AppStore, _ sender: Sender, verb: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let messages = store.meshDiagnostics.events.map(\.message)
        let short = sender.deviceID.prefix(8)
        let guestLine = "mesh: guest \(short) refused \(verb): \(Self.guestRefusal)"
        let unknownLine = "mesh: unknown sender \(short) refused \(verb): no pin for the sender"
        switch sender {
        case .guest:
            #expect(messages.contains(guestLine), sourceLocation: sourceLocation)
            #expect(!messages.contains(unknownLine), sourceLocation: sourceLocation)
        case .unknown:
            #expect(messages.contains(unknownLine), sourceLocation: sourceLocation)
            #expect(!messages.contains(guestLine), sourceLocation: sourceLocation)
        case .member:
            #expect(!messages.contains(guestLine), sourceLocation: sourceLocation)
            #expect(!messages.contains(unknownLine), sourceLocation: sourceLocation)
        }
    }

    // MARK: - Starts

    @Test(arguments: Sender.allCases)
    func startChatDirect(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        let started = await fixture.store.startChatDirect(
            StartChatRequest(projectID: ProjectID(rawValue: "gone"), message: "hello"),
            requestID: "req-direct", from: sender.deviceID)
        #expect(started.sessionID == nil)
        if sender == .member {
            #expect(started.error == "no such project")
        } else {
            #expect(started.error == Self.guestStartRefusal)
        }
        expectRefusalLogged(fixture.store, sender, verb: "startChatDirect")
    }

    @Test(arguments: Sender.allCases)
    func startChatAcknowledged(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        let started = await fixture.store.startChatAcknowledged(
            StartChatRequest(projectID: ProjectID(rawValue: "gone"), message: "hello"),
            requestID: "intent-\(sender.rawValue)", from: sender.deviceID)
        #expect(started.sessionID == nil)
        if sender == .member {
            #expect(started.error != Self.guestStartRefusal)
        } else {
            #expect(started.error == Self.guestStartRefusal)
        }
        expectRefusalLogged(fixture.store, sender, verb: "startChat")
    }

    // MARK: - Projects

    @Test(arguments: Sender.allCases)
    func createProjectFromASender(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        var created: WireProjectCreated?
        var thrown: WireError?
        do {
            created = try await fixture.store.createProject(
                WireCreateProjectRequest(gitURL: "", requestID: "create-1"),
                from: sender.deviceID)
        } catch let error as WireError {
            thrown = error
        }
        if sender == .member {
            // Past the backstop, into `createProject(_:)`, which refuses the empty URL.
            #expect(thrown?.code == .malformed)
        } else {
            #expect(thrown == nil)
            #expect(created?.error == Self.guestRefusal)
        }
        expectRefusalLogged(fixture.store, sender, verb: "createProject")
    }

    @Test(arguments: Sender.allCases)
    func materializeProject(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        var thrown: WireError?
        do {
            _ = try await fixture.store.materializeProject(
                WireCreateProjectRequest(gitURL: "", requestID: "acq-1"), from: sender.deviceID)
        } catch let error as WireError {
            thrown = error
        }
        if sender == .member {
            // Past the backstop: a request with no materialization source is unsupported.
            #expect(thrown?.code == .unsupported)
        } else {
            #expect(thrown?.code == .unauthorized)
            #expect(thrown?.message == "Guest devices can't start projects on this build.")
        }
        expectRefusalLogged(fixture.store, sender, verb: "createProject")
    }

    // MARK: - Transfer

    @Test(arguments: Sender.allCases)
    func transferOffer(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        let offer = TransferOffer(
            transferID: "x-\(sender.rawValue)",
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode, backendSessionID: nil,
                title: "t", branch: "nucleic/feature", baseSHA: "abc",
                model: nil, effort: nil, lastSeq: 0, createdAt: Date(timeIntervalSince1970: 1)),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "unknown"), name: "ghost",
                rootCommitSHA: "nope", normalizedRemote: nil, defaultBranch: "main"),
            transcriptHeaderVersion: SessionHeader.currentVersion,
            availableBaseSHAs: ["abc"], knownItems: [])
        let replies = await fixture.store.receiveTransferOffer(offer, from: sender.deviceID)
        switch (sender, replies.first) {
        case (.member, .transferReject(let reject)?):
            #expect(reject.reason == .projectNotFound)
        case (.guest, .error(let error)?), (.unknown, .error(let error)?):
            #expect(error.code == .unauthorized)
            #expect(error.message == Self.guestRefusal)
        default:
            Issue.record("unexpected replies for \(sender): \(replies)")
        }
        expectRefusalLogged(fixture.store, sender, verb: "transferOffer")
    }

    // MARK: - App commands (both transports)

    @Test(arguments: Sender.allCases)
    func syncAppRequest(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        var refused = false
        do {
            try await fixture.store.handleAppRequest(
                SyncAppMessage(namespace: "com.nucleic.test.none", body: .null),
                from: SyncAppMessagePeer(
                    deviceID: sender.deviceID, deviceName: "Peer", grantedScope: .control))
        } catch let error as WireError {
            refused = error.code == .unauthorized && error.message == Self.guestRefusal
        } catch {}
        #expect(refused == (sender != .member))
        expectRefusalLogged(fixture.store, sender, verb: "appRequest")
    }

    @Test(arguments: Sender.allCases)
    func nodeAppRequest(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        var refused = false
        do {
            try await fixture.store.handleAppRequest(
                HydrangeaAppMessage(namespace: "com.nucleic.test.none", body: .null),
                from: HydrangeaAppMessagePeer(
                    deviceID: sender.deviceID, deviceName: "Peer", grantedScope: .control))
        } catch let error as WireError {
            refused = error.code == .unauthorized && error.message == Self.guestRefusal
        } catch {}
        #expect(refused == (sender != .member))
        expectRefusalLogged(fixture.store, sender, verb: "appRequest")
    }

    // MARK: - Session control and intelligence

    @Test(arguments: Sender.allCases)
    func composerTyping(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        await fixture.store.receiveComposerTyping(
            WireComposerTyping(sessionID: SessionID(rawValue: "s1"), text: "hi", active: false),
            from: sender.deviceID)
        expectRefusalLogged(fixture.store, sender, verb: "composerTyping")
    }

    @Test(arguments: Sender.allCases)
    func intelligenceWorker(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        await fixture.store.intelligenceWorkerConnected(
            deviceID: sender.deviceID, connectionID: "c1",
            profile: IntelligenceWorkerProfile(deviceClass: .desktop), send: { _ in })
        expectRefusalLogged(fixture.store, sender, verb: "intelligenceWorker")
        await fixture.store.intelligenceWorkerDisconnected(
            deviceID: sender.deviceID, connectionID: "c1")
    }

    @Test(arguments: Sender.allCases)
    func intelligenceResult(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        await fixture.store.receiveIntelligenceResult(
            WireIntelligenceResult(id: "job-1", outputs: ["x"]), from: sender.deviceID)
        expectRefusalLogged(fixture.store, sender, verb: "intelligenceResult")
    }

    // MARK: - Agent sign-in (both paths)

    /// The node's path (`HydrangeaHostDelegate.beginAgentLogin`). The member control asks for a
    /// provider no host signs in to, so it gets past the backstop and fails fast without starting
    /// a real sign-in.
    @Test(arguments: Sender.allCases)
    func nodeAgentLogin(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        let stream = await fixture.store.beginAgentLogin(
            WireAgentLoginBegin(
                requestID: "login-1", provider: AgentLoginProvider(rawValue: "no-such-provider")),
            from: sender.deviceID)
        var iterator = stream.makeAsyncIterator()
        guard case .result(let result)? = await iterator.next() else {
            Issue.record("expected a result")
            return
        }
        if sender == .member {
            #expect(result.error == "This host can't sign in to “no-such-provider”.")
        } else {
            #expect(result.error == "Sign-in from a guest device is not available.")
        }
        expectRefusalLogged(fixture.store, sender, verb: "agentLoginBegin")
    }

    private actor Sent {
        var messages: [HostMsg] = []
        func append(_ message: HostMsg) { messages.append(message) }
    }

    /// The sync server's path (`SyncHostBridge.beginAgentLogin`).
    @Test(arguments: Sender.allCases)
    func syncAgentLogin(_ sender: Sender) async throws {
        let fixture = try await pinnedFixture()
        defer { fixture.cleanup() }
        let sent = Sent()
        await fixture.store.beginAgentLogin(
            WireAgentLoginBegin(
                requestID: "login-2", provider: AgentLoginProvider(rawValue: "no-such-provider")),
            from: sender.deviceID, send: { await sent.append($0) })
        if sender == .member {
            // The flow runs in its own task and answers with the coordinator's own failure.
            #expect(await hydrangeaEventually {
                await sent.messages.contains {
                    if case .agentLoginResult(let result) = $0 {
                        result.error == "This host can't sign in to “no-such-provider”."
                    } else { false }
                }
            })
        } else {
            let messages = await sent.messages
            guard case .error(let error)? = messages.first else {
                Issue.record("expected an error, got \(messages)")
                return
            }
            #expect(error.code == .unauthorized)
            #expect(error.message == Self.guestRefusal)
        }
        expectRefusalLogged(fixture.store, sender, verb: "agentLoginBegin")
    }

    // MARK: - Live views (`NucleicLiveViewService.openLiveView` itself)

    /// Opens a view from a real `SyncClient` over a loopback `SyncHost` whose bridge hands the
    /// open to `NucleicLiveViewService.openLiveView` the way the node adapter does. The peer is
    /// "iphone-1"; `store` decides what it is. Returns the reason the view closed with.
    private func openViewReason(_ store: AppStore) async throws -> LiveViewCloseReason? {
        let service = NucleicLiveViewService(store: store)
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeLiveViews: true))
        await bridge.setLiveViewOpener { request, sink in
            let producer = try await service.openLiveView(
                HydrangeaLiveViewRequest(request), sink: HydrangeaLiveViewSink(sink))
            return HydrangeaLiveViewProducerAdapter(producer)
        }
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverChannel))
        defer { Task { await host.stop() } }
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientChannel, identity: DeviceIdentity(),
            hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-1",
            deviceLabel: "iPhone", scopeClaim: .control,
            clientCaps: WireClientCapabilities(canReceiveLiveViews: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }

        // A namespace no view serves: a member gets past the sender check to `.unsupported`.
        let view = try await client.openView(namespace: "com.nucleic.view.none")
        let watchdog = Task {
            try await Task.sleep(for: .seconds(5))
            await view.close()
        }
        defer { watchdog.cancel() }
        do {
            for try await _ in view.frames {}
            return nil
        } catch let terminated as LiveViewTerminated {
            return terminated.reason
        }
    }

    @Test(arguments: Sender.allCases)
    func openLiveView(_ sender: Sender) async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let peerID = "iphone-1"
        switch sender {
        case .guest:
            await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([
                Self.pin(peerID, kind: .iphone, trust: .guest,
                    grant: GuestGrant(
                        deviceID: peerID, grants: [.meshView, .meshDispatch],
                        projects: [GuestGrant.allProjects], revision: 1,
                        grantedBy: "mac-granter", grantedAtMilliseconds: 1_800_000_000_000))
            ]))
        case .unknown:
            break
        case .member:
            await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([
                Self.pin(peerID, kind: .iphone)
            ]))
        }

        let reason = try await openViewReason(fixture.store)
        let messages = fixture.store.meshDiagnostics.events.map(\.message)
        let verb = "view com.nucleic.view.none"
        switch sender {
        case .guest:
            #expect(reason == .forbidden)
            #expect(messages.contains("mesh: guest iphone-1 refused \(verb): \(Self.guestRefusal)"))
        case .unknown:
            #expect(reason == .forbidden)
            #expect(messages.contains(
                "mesh: unknown sender iphone-1 refused \(verb): no pin for the sender"))
            #expect(!messages.contains { $0.hasPrefix("mesh: guest iphone-1") })
        case .member:
            #expect(reason == .unsupported)
            #expect(!messages.contains { $0.contains("refused \(verb)") })
        }
    }

    // MARK: - The authoritative store, with a server running

    /// While the server runs, the sender's pin is read from the store the connection layer
    /// checks, not from `pairedDevices`, which trails it by a fold: a guest pinned there but not yet
    /// folded is refused as a guest, a member pinned there but not yet folded passes, a member the
    /// gossip just turned into a guest is refused, and a pin gone from the store (still in the
    /// projection) is unknown.
    @Test func theRuleReadsTheAuthoritativeStoreWhileTheServerRuns() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let store = fixture.store
        #expect(store.syncPairedStore != nil)

        let grant = { (id: String) in
            try GuestGrant.issue(
                to: id, terms: GuestGrantTerms(grants: [.meshView], projects: ["project.x"]),
                revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        }
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: "fresh-guest", label: "Fresh guest", staticPublicKey: Data(repeating: 1, count: 32),
            scope: .view, pairedAt: Self.at, kind: .mac, trust: .guest,
            grant: try grant("fresh-guest")))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: "fresh-member", label: "Fresh member",
            staticPublicKey: Data(repeating: 2, count: 32), scope: .control, pairedAt: Self.at,
            kind: .mac))
        // Not folded: the projection does not know either yet.
        #expect(!store.pairedDevices.contains { $0.deviceID == "fresh-guest" })
        #expect(!store.isGuestPin("fresh-guest"))

        #expect(await store.senderPinStanding("fresh-guest") == .guest)
        #expect(await store.senderPinStanding("fresh-member") == .member)
        #expect(await store.refusesGuestSender("fresh-guest", verb: "transferOffer"))
        #expect(await !store.refusesGuestSender("fresh-member", verb: "transferOffer"))
        #expect(store.meshDiagnostics.events.contains {
            $0.message == "mesh: guest fresh-gu refused transferOffer: \(Self.guestRefusal)"
        })

        // A member turned guest by gossip (T3-9): the store says guest before the fold does.
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: "fresh-member", label: "Fresh member",
            staticPublicKey: Data(repeating: 2, count: 32), scope: .view, pairedAt: Self.at,
            kind: .mac, trust: .guest, grant: try grant("fresh-member")))
        #expect(await store.senderPinStanding("fresh-member") == .guest)

        // A pin the projection still holds but the store has dropped (just revoked): unknown.
        store.pairedDevices.append(PairedDevice(
            deviceID: "just-revoked", label: "Revoked", staticPublicKey: Data(repeating: 3, count: 32),
            scope: .control, pairedAt: Self.at, kind: .mac))
        #expect(await store.senderPinStanding("just-revoked") == .unknown)

        await store.stopSyncServer()
    }

    // MARK: - `updateGuestGrant`'s error mapping

    @Test func updateGuestGrantWithoutANodeIsMeshOffline() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaNode == nil)
        await #expect(throws: PeerPairError.meshOffline) {
            try await fixture.store.updateGuestGrant(
                deviceID: "guest", terms: GuestGrantTerms(grants: [.meshView]))
        }
    }

    @Test func updateGuestGrantRethrowsTheNodesRefusalsAndSignsForAGuest() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let store = fixture.store
        let terms = GuestGrantTerms(grants: [.meshView])

        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: "a-member", label: "Member", staticPublicKey: Data(repeating: 4, count: 32),
            scope: .control, pairedAt: Self.at, kind: .mac))
        await #expect(throws: HydrangeaGuestGrantError.notAPairedGuest) {
            try await store.updateGuestGrant(deviceID: "a-member", terms: terms)
        }
        await #expect(throws: HydrangeaGuestGrantError.notAPairedGuest) {
            try await store.updateGuestGrant(deviceID: "no-such-device", terms: terms)
        }

        // A grantless guest is confirmed at revision 1.
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: "a-guest", label: "Guest", staticPublicKey: Data(repeating: 5, count: 32),
            scope: .view, pairedAt: Self.at, kind: .headless, trust: .guest))
        try await store.updateGuestGrant(deviceID: "a-guest", terms: terms)
        let signed = await runtime.pairedStore.device("a-guest")
        #expect(signed?.grant?.revision == 1)
        #expect(signed?.grant?.terms == terms)

        await store.stopSyncServer()
    }
}
