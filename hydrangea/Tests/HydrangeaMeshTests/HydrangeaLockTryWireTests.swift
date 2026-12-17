import Foundation
import HydrangeaProtocol
import HydrangeaTestSupport
import Testing

@testable import HydrangeaMesh

/// OPT-1.5, the wire part, mesh half: `hydrangeaLockTryAcquire` / `hydrangeaLockTryDecision` through
/// the real `ConnectionHandler`, `SyncHost`, `PeerClient` and `SyncClient`, over a link model (an
/// in-order queue per direction, a one-way delay, cuts and refused dials, virtual time driven by the
/// test; never instant delivery). The lock policy itself is the node's and is tested there
/// (`HydrangeaLockTryTests`); this half tests what the mesh owns: the capability gate, scope and
/// format gates, the size limit, correlation and timeout of the decision, and one capability read per
/// connection.
@Suite("OPT-1.5 batched lock request (mesh wire, link model)", .serialized)
struct HydrangeaLockTryWireTests {
    // MARK: - the link model (test-local, as in the node's `ProbeLink.swift`)

    final class Link: @unchecked Sendable {
        private struct Event { let at: Double; let seq: Int; let run: @Sendable () -> Void }
        private let lock = NSLock()
        private var events: [Event] = []
        private var seq = 0
        private var clock = 0.0
        private var activityValue = 0
        private var oneWayValue = 0.0
        private var toHost = 0
        var now: Double { lock.withLock { clock } }
        var activity: Int { lock.withLock { activityValue } }
        var pending: Int { lock.withLock { events.count } }
        var framesToHost: Int { lock.withLock { toHost } }
        func configure(oneWay: Double) { lock.withLock { oneWayValue = oneWay } }

        func transmit(towardsHost: Bool, deliver: @escaping @Sendable () -> Void) {
            lock.withLock {
                seq += 1
                activityValue += 1
                if towardsHost { toHost += 1 }
                events.append(Event(at: clock + oneWayValue, seq: seq, run: deliver))
            }
        }

        func step() -> Bool {
            let next: Event? = lock.withLock {
                guard let index = events.indices.min(by: {
                    (events[$0].at, events[$0].seq) < (events[$1].at, events[$1].seq)
                }) else { return nil }
                let event = events.remove(at: index)
                clock = max(clock, event.at)
                activityValue += 1
                return event
            }
            guard let next else { return false }
            next.run()
            return true
        }

        func settle() async {
            var stable = 0
            var last = activity
            while stable < 6 {
                try? await Task.sleep(for: .milliseconds(1))
                let current = activity
                if current == last { stable += 1 } else { stable = 0 }
                last = current
            }
        }

        /// Drives the model until `done` holds; waits in real time (bounded by `patience`) when
        /// nothing is pending, for a client that redials on a real timer.
        @discardableResult
        func run(patience: Double = 10, until done: @Sendable () async -> Bool) async -> Bool {
            var idleSince: Date?
            while true {
                await settle()
                if await done() { return true }
                if now > 36_000 { return false }
                if step() { idleSince = nil; continue }
                let started = idleSince ?? Date()
                idleSince = started
                if Date().timeIntervalSince(started) >= patience { return await done() }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    final class Endpoint: FrameChannel, @unchecked Sendable {
        let peerDescription: String
        private let link: Link
        private let towardsHost: Bool
        private let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var closed = false
        fileprivate var peer: Endpoint?

        fileprivate init(name: String, link: Link, towardsHost: Bool) {
            peerDescription = name
            self.link = link
            self.towardsHost = towardsHost
            var cont: AsyncStream<Data>.Continuation!
            stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
            continuation = cont
        }
        func frames() -> AsyncStream<Data> { stream }
        func send(_ frame: Data) {
            guard !lock.withLock({ closed }) else { return }
            let target = peer
            link.transmit(towardsHost: towardsHost) { target?.continuation.yield(frame) }
        }
        func close() {
            let already = lock.withLock { () -> Bool in defer { closed = true }; return closed }
            continuation.finish()
            if !already { peer?.close() }
        }
        static func pair(link: Link) -> (client: Endpoint, server: Endpoint) {
            let c = Endpoint(name: "try-client", link: link, towardsHost: true)
            let s = Endpoint(name: "try-server", link: link, towardsHost: false)
            c.peer = s
            s.peer = c
            return (c, s)
        }
    }

    final class Listener: SyncListener, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<any FrameChannel>.Continuation?
        func start() throws -> AsyncStream<any FrameChannel> {
            AsyncStream { continuation in lock.withLock { self.continuation = continuation } }
        }
        func push(_ connection: any FrameChannel) { lock.withLock { continuation }?.yield(connection) }
        func stop() { lock.withLock { continuation }?.finish() }
    }

    /// Dials by the relay membership token of the endpoint: one listener per host, so one client can
    /// be connected to several hosts at once.
    final class Dialer: PeerDialer, @unchecked Sendable {
        let link: Link
        private let lock = NSLock()
        private var listeners: [String: Listener] = [:]
        private var live: [String: Endpoint] = [:]
        private var refusing = false
        init(link: Link) { self.link = link }
        func register(token: String, listener: Listener) { lock.withLock { listeners[token] = listener } }
        func refuse(_ value: Bool) { lock.withLock { refusing = value } }
        func cut(token: String) { lock.withLock { live[token] }?.close() }
        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            guard case .relay(_, let token) = endpoint else { throw PeerDialError.unreachable("try link") }
            let (refused, listener) = lock.withLock { (refusing, listeners[token]) }
            if refused { throw PeerDialError.unreachable("try link: refused") }
            guard let listener else { throw PeerDialError.unreachable("try link: no such host") }
            let (client, server) = Endpoint.pair(link: link)
            lock.withLock { live[token] = client }
            listener.push(server)
            return client
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        func set(_ value: T) { lock.withLock { stored = value } }
        var value: T? { lock.withLock { stored } }
    }

    // MARK: - a host whose lock authority is an in-memory table

    /// What the bridge answers a batched request with.
    enum Mode: Sendable { case honest, silent, wrongHolder }

    actor TryBridge: SyncHostBridge {
        let hostInfo: HostInfo
        let capabilities: WireCapabilities
        let modelCatalog = WireModelCatalog.empty
        private let mode: Mode
        private(set) var tryRequests: [HydrangeaLockTryRequest] = []
        private(set) var acquires = 0
        private var held: [String: String] = [:]  // path -> holder

        init(name: String, announcesTry: Bool, mode: Mode = .honest) {
            hostInfo = HostInfo(hostID: name, hostName: name)
            var capabilities = WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)
            capabilities.canTryAcquireLocks = announcesTry
            self.capabilities = capabilities
            self.mode = mode
        }

        func hydrangeaLockTryAcquire(
            _ request: HydrangeaLockTryRequest, from deviceID: String
        ) async -> HydrangeaLockTryDecision {
            tryRequests.append(request)
            if mode == .silent {
                // Never answers within the test's decision timeout.
                try? await Task.sleep(for: .seconds(30))
            }
            var granted: [String] = [], denied: [String] = []
            for path in Set(request.paths).sorted() {
                if held[path] == nil || held[path] == request.sessionID {
                    held[path] = request.sessionID
                    granted.append(path)
                } else {
                    denied.append(path)
                }
            }
            return HydrangeaLockTryDecision(
                requestID: request.requestID, projectUUID: request.projectUUID,
                domainRef: request.domainRef,
                sessionID: mode == .wrongHolder ? "someone-else" : request.sessionID,
                granted: granted, denied: denied)
        }
        func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { false }
        func hydrangeaLockAcquire(
            _ request: HydrangeaLockRequest, from deviceID: String
        ) async -> HydrangeaLockDecisionMsg.Outcome {
            acquires += 1
            return .granted
        }
        func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { true }
        var heldCount: Int { held.count }

        func sessionSummaries() async -> [WireSessionSummary] { [] }
        func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
        func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
        func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
        func interrupt(_ id: SessionID) async throws {}
        func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
        func dashboardSnapshot() async -> DashboardSnapshot { .empty }
        func startChat(_ request: StartChatRequest) async throws {}
        func captureTodo(_ request: CaptureTodoRequest) async throws {}
        func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
        func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
        func remoteDeleteTodo(_ id: TodoID) async throws {}
        func renameSession(_ id: SessionID, to title: String) async throws {}
        func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
        func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
        func deleteSessionRemote(_ id: SessionID) async throws {}
        func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
        func discard(_ id: SessionID) async throws {}
        func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
        func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
        func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
        func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
        func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
        func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
        func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
        func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
        func credentialTombstones() async -> [CredentialTombstone]? { [] }
        func broadcasts() -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
    }

    // MARK: - the mesh: one client, any number of hosts

    struct Mesh {
        let link: Link
        let dialer: Dialer
        let client: PeerClient
        let hosts: [String: (host: SyncHost, bridge: TryBridge, deviceID: String)]

        static func make(
            _ specs: [(token: String, bridge: TryBridge, scope: DeviceScope)]
        ) async throws -> Mesh {
            let link = Link()
            let dialer = Dialer(link: link)
            let clientIdentity = DeviceIdentity()
            let clientStore = InMemoryPairedDeviceStore()
            var hosts: [String: (host: SyncHost, bridge: TryBridge, deviceID: String)] = [:]
            for spec in specs {
                let identity = DeviceIdentity()
                let store = InMemoryPairedDeviceStore()
                let listener = Listener()
                let host = SyncHost(
                    identity: identity, bridge: spec.bridge, store: store,
                    dedupGrace: .milliseconds(50))
                try await host.start(listener: listener)
                await store.upsert(PairedDevice(
                    deviceID: clientIdentity.hostID, label: "Try Client",
                    staticPublicKey: clientIdentity.staticPublicKey,
                    scope: spec.scope, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
                await clientStore.upsert(PairedDevice(
                    deviceID: identity.hostID, label: "Host \(spec.token)",
                    staticPublicKey: identity.staticPublicKey,
                    scope: spec.scope, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
                    relayMembershipToken: spec.token))
                dialer.register(token: spec.token, listener: listener)
                hosts[spec.token] = (host, spec.bridge, identity.hostID)
            }
            let client = PeerClient(
                identity: clientIdentity, store: clientStore, dialer: dialer,
                config: PeerClient.Config(
                    deviceID: clientIdentity.hostID, deviceLabel: "Try Client",
                    maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                    directEnabled: false))
            _ = await client.start()
            let mesh = Mesh(link: link, dialer: dialer, client: client, hosts: hosts)
            let count = specs.count
            let connected = await link.run {
                (await client.presences()).filter(\.connected).count == count
            }
            guard connected else { throw TryWireError.notConnected }
            return mesh
        }

        func stop() async {
            await client.stop()
            for entry in hosts.values { await entry.host.stop() }
        }

        func deviceID(_ token: String) -> String { hosts[token]!.deviceID }

        func tryAsk(
            _ token: String, holder: String = "user@dev#0a0a0a0a-1234-4567-89ab-0123456789ab",
            paths: [String]
        ) async -> HydrangeaLockTryDecision? {
            let box = Box<HydrangeaLockTryDecision?>()
            let done = Flag()
            let client = client, device = deviceID(token)
            Task {
                box.set(await client.hydrangeaLockTryAcquire(
                    projectUUID: TryConstants.project, domainRef: "main", sessionID: holder,
                    paths: paths, authorityEpoch: nil, from: device))
                done.set()
            }
            await link.run { done.isSet }
            return box.value.flatMap { $0 }
        }
    }

    enum TryWireError: Error { case notConnected }
    enum TryConstants {
        static let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
    }

    private func paths(_ n: Int) -> [String] { (0..<n).map { "src/file\($0).swift" } }

    // MARK: - tests

    @Test func theVerbIsServedAndTheDecisionIsCorrelatedThroughTheRealHostAndClient() async throws {
        let bridge = TryBridge(name: "new", announcesTry: true)
        let mesh = try await Mesh.make([("new", bridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        let holder = "user@dev#0a0a0a0a-1234-4567-89ab-0123456789ab"
        let decision = try #require(await mesh.tryAsk("new", holder: holder, paths: ["a", "b", "a"]))
        #expect(decision.refusal == nil)
        #expect(decision.granted == ["a", "b"] && decision.denied.isEmpty)
        #expect(decision.sessionID == holder && decision.projectUUID == TryConstants.project)
        let seen = await bridge.tryRequests
        #expect(seen.count == 1)
        #expect(seen.first?.paths == ["a", "b", "a"], "the connection hands the request over as sent")
        #expect(seen.first?.authorityEpoch == nil, "the epoch is carried and unused: nil is sent")
        #expect(await bridge.acquires == 0)
    }

    @Test func aClientNeverSendsTheVerbToAHostThatDidNotAnnounceIt() async throws {
        let bridge = TryBridge(name: "old", announcesTry: false)
        let mesh = try await Mesh.make([("old", bridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        #expect(await mesh.client.canTryAcquireLocks(on: mesh.deviceID("old")) == false)
        let before = mesh.link.framesToHost
        let decision = await mesh.tryAsk("old", paths: ["a"])
        #expect(decision == nil)
        #expect(mesh.link.framesToHost == before, "not a single frame: an older host throws on the tag")
        #expect(await bridge.tryRequests.isEmpty)
    }

    /// One client, two hosts, one of each build: the capability is read from each connection's own
    /// Welcome; there is no mesh-wide mode.
    @Test func aMeshWithBothKindsOfHostReadsTheCapabilityPerConnection() async throws {
        let newBridge = TryBridge(name: "new", announcesTry: true)
        let oldBridge = TryBridge(name: "old", announcesTry: false)
        let mesh = try await Mesh.make([("new", newBridge, .control), ("old", oldBridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        #expect(await mesh.client.canTryAcquireLocks(on: mesh.deviceID("new")) == true)
        #expect(await mesh.client.canTryAcquireLocks(on: mesh.deviceID("old")) == false)
        #expect(await mesh.client.canTryAcquireLocks(on: "nobody") == nil)
        let onNew = await mesh.tryAsk("new", paths: ["a"])
        let onOld = await mesh.tryAsk("old", paths: ["a"])
        #expect(onNew?.granted == ["a"])
        #expect(onOld == nil)
        let newSeen = await newBridge.tryRequests.count, oldSeen = await oldBridge.tryRequests.count
        #expect(newSeen == 1 && oldSeen == 0)
    }

    @Test func aHostWithoutAControlScopeGrantAnswersNoDecisionAndTheBridgeIsNeverAsked() async throws {
        let bridge = TryBridge(name: "view", announcesTry: true)
        let mesh = try await Mesh.make([("view", bridge, .view)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        await mesh.client.setHydrangeaLockTryTimeout(.milliseconds(300))
        let decision = await mesh.tryAsk("view", paths: ["a"])
        #expect(decision == nil, "mutating verb: control scope or no grant")
        #expect(await bridge.tryRequests.isEmpty)
    }

    @Test func aDecisionThatIsNotTheAnswerToTheRequestSettlesNothing() async throws {
        let bridge = TryBridge(name: "liar", announcesTry: true, mode: .wrongHolder)
        let mesh = try await Mesh.make([("liar", bridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        await mesh.client.setHydrangeaLockTryTimeout(.milliseconds(300))
        let decision = await mesh.tryAsk("liar", paths: ["a"])
        #expect(decision == nil, "a decision for another holder is dropped; the wait ends in nil")
    }

    @Test func noDecisionWithinTheTimeoutIsNilAndNeverAGrant() async throws {
        let bridge = TryBridge(name: "slow", announcesTry: true, mode: .silent)
        let mesh = try await Mesh.make([("slow", bridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.01)
        await mesh.client.setHydrangeaLockTryTimeout(.milliseconds(200))
        let started = Date()
        let decision = await mesh.tryAsk("slow", paths: ["a"])
        #expect(decision == nil)
        #expect(Date().timeIntervalSince(started) < 10)
        // Still the same connection and the capability is still read from it.
        #expect(await mesh.client.canTryAcquireLocks(on: mesh.deviceID("slow")) == true)
    }

    @Test func aCutBetweenRequestAndDecisionIsNilAndTheRetryGetsTheSameAnswer() async throws {
        let bridge = TryBridge(name: "new", announcesTry: true)
        let mesh = try await Mesh.make([("new", bridge, .control)])
        defer { Task { await mesh.stop() } }
        mesh.link.configure(oneWay: 0.5)
        let holder = "user@dev#0a0a0a0a-1234-4567-89ab-0123456789ab"
        let box = Box<HydrangeaLockTryDecision?>()
        let done = Flag()
        let client = mesh.client, device = mesh.deviceID("new")
        Task {
            box.set(await client.hydrangeaLockTryAcquire(
                projectUUID: TryConstants.project, domainRef: "main", sessionID: holder,
                paths: ["a", "b"], authorityEpoch: nil, from: device))
            done.set()
        }
        // The host has the request and has granted; the wire dies with the decision in flight.
        let bridgeRef = bridge
        await mesh.link.run { await bridgeRef.tryRequests.count == 1 }
        mesh.dialer.cut(token: "new")
        await mesh.link.run { done.isSet }
        #expect(done.isSet)
        #expect(box.value.flatMap { $0 } == nil, "the lost decision is nil, never a grant")
        #expect(await bridge.heldCount == 2, "the host did grant: the client must not conclude it did not")

        // The client redials; asking again under the same holder is answered the same way. The wait
        // is on what the request itself reads: first the end of the old connection (no live
        // connection: nil), then the NEW connection's Welcome (true). `presences().connected` is set
        // a hop after the connection state, on either side of a cut, and is not what a request reads.
        await mesh.link.run(patience: 2) { await client.canTryAcquireLocks(on: device) == nil }
        let reconnected = await mesh.link.run {
            await client.canTryAcquireLocks(on: device) == true
        }
        #expect(reconnected)
        mesh.link.configure(oneWay: 0.01)
        // The first pushes after the new Welcome land before the request goes out.
        await mesh.link.run { mesh.link.pending == 0 }
        let againOrNil = await mesh.tryAsk("new", holder: holder, paths: ["a", "b"])
        let seenByHost = await bridge.tryRequests.count
        let again = try #require(againOrNil, "the host had seen \(seenByHost) request(s)")
        #expect(again.granted == ["a", "b"] && again.denied.isEmpty)
        #expect(await bridge.heldCount == 2)
    }

    // MARK: - the host's own gates, with a raw client (so the frame is ours to shape)

    private func rawClient(
        _ bridge: TryBridge, link: Link
    ) async throws -> (client: SyncClient, recorder: EventRecorder, host: SyncHost) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientEnd, serverEnd) = Endpoint.pair(link: link)
        let listener = Listener()
        try await host.start(listener: listener)
        listener.push(serverEnd)
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientEnd, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "raw-1", deviceLabel: "Raw")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        await link.run {
            await recorder.hasBuffered { if case .ready = $0 { return true } else { return false } }
        }
        return (client, recorder, host)
    }

    @Test func aNewerFormatAndAnOversizedRequestAreRefusedAtTheConnectionAndTakeNothing() async throws {
        let bridge = TryBridge(name: "new", announcesTry: true)
        let link = Link()
        link.configure(oneWay: 0.005)
        let (client, recorder, host) = try await rawClient(bridge, link: link)
        defer { Task { await host.stop() } }
        let holder = "user@dev#0a0a0a0a-1234-4567-89ab-0123456789ab"
        await client.send(.hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
            requestID: "future", projectUUID: TryConstants.project, domainRef: "main",
            sessionID: holder, paths: ["a"], formatVersion: HydrangeaFormat.version + 1)))
        await client.send(.hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
            requestID: "big", projectUUID: TryConstants.project, domainRef: "main",
            sessionID: holder, paths: paths(HydrangeaLockTryLimits.maxPaths + 1))))
        await client.send(.hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
            requestID: "ok", projectUUID: TryConstants.project, domainRef: "main",
            sessionID: holder, paths: ["a"])))
        @Sendable func arrived(_ id: String) -> @Sendable (SyncClient.Event) -> Bool {
            { if case .hydrangeaLockTryDecision(let d) = $0 { return d.requestID == id } else { return false } }
        }
        await link.run {
            let a = await recorder.hasBuffered(arrived("future"))
            let b = await recorder.hasBuffered(arrived("big"))
            let c = await recorder.hasBuffered(arrived("ok"))
            return a && b && c
        }
        var decisions: [String: HydrangeaLockTryDecision] = [:]
        for id in ["future", "big", "ok"] {
            if case .hydrangeaLockTryDecision(let d) = await recorder.waitFor(arrived(id)) {
                decisions[id] = d
            }
        }
        #expect(decisions["future"]?.refusal == .notPermitted)
        #expect(decisions["big"]?.refusal == .tooManyPaths)
        #expect(decisions["ok"]?.refusal == nil && decisions["ok"]?.granted == ["a"])
        for refused in ["future", "big"] {
            #expect(decisions[refused]?.granted.isEmpty == true && decisions[refused]?.denied.isEmpty == true)
        }
        let seen = await bridge.tryRequests
        #expect(seen.map(\.requestID) == ["ok"], "only the well-formed request reached the bridge")
    }
}
