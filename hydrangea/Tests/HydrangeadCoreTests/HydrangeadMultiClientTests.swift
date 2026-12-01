import Foundation
import HydrangeaProtocol
import HydrangeaToolServer
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A peer source the test points at whoever connects next, so one daemon serves several users.
/// The listener reads it as it accepts, before the `hello`, so a test that awaits each `welcome`
/// before the next dial never races it.
final class SwitchablePeerCredentials: HydrangeadPeerCredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: HydrangeadPeerCredentials

    init(_ peer: HydrangeadPeerCredentials) { current = peer }

    var next: HydrangeadPeerCredentials {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials? { next }
}

/// A connection the registry can count and close, without a socket.
final class FakeClientConnection: HydrangeadClientConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var closedFlag = false
    var closed: Bool { lock.withLock { closedFlag } }
    func close() { lock.withLock { closedFlag = true } }
}

/// Node tenancy T1: the multi-client control socket (plan §3.2, §9 "client registry, ownership,
/// routing and caps").
@Suite(.serialized) struct HydrangeadMultiClientTests {
    /// The daemon's own user (the test process).
    static var me: HydrangeadPeerCredentials {
        HydrangeadPeerCredentials(uid: UInt32(geteuid()), gid: UInt32(getegid()), pid: getpid())
    }
    /// Another user, admitted through the daemon's group.
    static var guest: HydrangeadPeerCredentials {
        HydrangeadPeerCredentials(uid: 4242, gid: 4242, groups: [UInt32(getegid())], pid: 7)
    }

    /// A daemon with no plugins (every start answers notInstalled; leases still work) whose control
    /// socket admits the test's own group, so a second uid can connect.
    static func daemon(_ peers: SwitchablePeerCredentials)
        -> (HydrangeadDaemon, HydrangeadConfiguration, String)
    {
        HydrangeadControlV1Tests.daemon(
            { $0.control.allowedGroups = [String(getegid())] }, peer: peers,
            plugins: HydrangeadPluginRegistry())
    }

    static func connect(
        _ configuration: HydrangeadConfiguration, _ peers: SwitchablePeerCredentials,
        as peer: HydrangeadPeerCredentials, name: String
    ) async throws -> HydrangeadControlClient {
        peers.next = peer
        return try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: name, clientVersion: "test-1")
    }

    /// The error code a call threw, or nil when it succeeded.
    static func code(_ body: () async throws -> Void) async -> ControlErrorCode? {
        do {
            try await body()
            return nil
        } catch let error as ControlError {
            return error.code
        } catch {
            return ControlErrorCode(rawValue: "other: \(error)")
        }
    }

    /// Read a session until a `runFinished` arrives, from `cursor`; the cursor it ends on.
    static func readTurn(
        _ client: HydrangeadControlClient, _ id: SessionID, from cursor: UInt64,
        scope: ControlListScope? = nil
    ) async throws -> (tags: [String], cursor: UInt64) {
        var cursor = cursor
        var tags: [String] = []
        for _ in 0..<20 where !tags.contains("runFinished") {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2, scope: scope)
            tags += page.events.map(\.event.kind.tag)
            cursor = page.next
        }
        return (tags, cursor)
    }

    @Test("two clients run independent sessions with independent cursors; an operator reads both with scope all")
    func twoClientsIndependentSessions() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, configuration, root) = HydrangeadSessionTests.daemon(
            agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let path = configuration.controlSocketPath

        // The first named client of the daemon's own user is the operator; the next ones are pending.
        let operatorClient = try await HydrangeadControlClient.connect(path: path, client: "org.example.operator")
        defer { operatorClient.close() }
        #expect(operatorClient.welcome.client?.state == .approved)
        #expect(operatorClient.welcome.client?.rights.contains(.operator) == true)
        let a = try await HydrangeadControlClient.connect(path: path, client: "com.example.a")
        defer { a.close() }
        let b = try await HydrangeadControlClient.connect(path: path, client: "com.example.b")
        defer { b.close() }
        #expect(a.welcome.client?.state == .pending)
        #expect(a.welcome.client?.rights == [.sessionsOwn])
        #expect(a.welcome.client?.clientID != b.welcome.client?.clientID)

        // A pending client keeps today's v1 verbs on its own sessions.
        let sessionA = try await a.startSession(
            ControlSessionStart(backend: .codexExec, input: AgentInput(text: "ping"), workdir: agents.url.path))
        let sessionB = try await b.startSession(
            ControlSessionStart(backend: .codexExec, input: AgentInput(text: "ping"), workdir: agents.url.path))
        let turnA = try await Self.readTurn(a, sessionA, from: 0)
        let turnB = try await Self.readTurn(b, sessionB, from: 0)
        #expect(turnA.tags.contains("runFinished") && turnB.tags.contains("runFinished"))
        #expect(try await a.sessions().map(\.sessionID) == [sessionA])
        #expect(try await b.sessions().map(\.sessionID) == [sessionB])

        // Neither reaches the other's session.
        #expect(await Self.code { _ = try await a.sessionEvents(sessionB, after: 0) } == .clientNotApproved)
        #expect(await Self.code { try await a.sendInput(sessionB, AgentInput(text: "hi")) } == .clientNotApproved)
        #expect(await Self.code { _ = try await a.stopSession(sessionB) } == .clientNotApproved)
        #expect(await Self.code { _ = try await a.sessions(scope: .all) } == .clientNotApproved)

        // The operator sees its own by default, everything when it asks, and must ask to read.
        #expect(try await operatorClient.sessions().isEmpty)
        #expect(Set(try await operatorClient.sessions(scope: .all).map(\.sessionID)) == [sessionA, sessionB])
        #expect(
            await Self.code { _ = try await operatorClient.sessionEvents(sessionB, after: 0) }
                == .clientNotApproved)
        let operatorTurn = try await Self.readTurn(operatorClient, sessionB, from: 0, scope: .all)
        #expect(operatorTurn.tags.contains("runFinished"))

        // Fan-out: B and the operator park on B's session at once, each on its own cursor, and one
        // append wakes both.
        let parkedB = Task { try await b.sessionEvents(sessionB, after: turnB.cursor, waitSeconds: 10) }
        let parkedOperator = Task {
            try await operatorClient.sessionEvents(
                sessionB, after: operatorTurn.cursor, waitSeconds: 10, scope: .all)
        }
        try await Task.sleep(for: .milliseconds(300))
        try await b.sendInput(sessionB, AgentInput(text: "again"))
        let wokeB = try await parkedB.value
        let wokeOperator = try await parkedOperator.value
        #expect(!wokeB.events.isEmpty && !wokeOperator.events.isEmpty)
        #expect(wokeB.events.allSatisfy { $0.cursor > turnB.cursor })
        #expect(wokeOperator.events.allSatisfy { $0.cursor > operatorTurn.cursor })
        // A's cursor on its own session is untouched by B's traffic.
        let quietA = try await a.sessionEvents(sessionA, after: turnA.cursor)
        #expect(quietA.events.isEmpty && quietA.next == turnA.cursor)

        #expect(try await a.stopSession(sessionA))
        #expect(try await operatorClient.stopSession(sessionB))
    }

    @Test("a pending client is refused beyond its own sessions and admitted after approval")
    func pendingThenApproved() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let guest = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { guest.close() }
        let guestID = try #require(guest.welcome.client?.clientID)
        #expect(guest.welcome.client?.state == .pending)
        #expect(guest.welcome.client?.uid == 4242)
        #expect(guest.welcome.client?.clientVersion == "test-1")
        #expect(guest.welcome.peer.grant == .group)

        // What it started or leased is its own.
        try await guest.ping()
        _ = try await guest.status()
        let own = SessionID(rawValue: "S-guest")
        _ = try await guest.openLease(ControlLeaseOpen(sessionID: own, backend: .claudeCode))
        #expect(try await guest.sessions().map(\.sessionID) == [own])

        // Beyond it: another client's session, the pairing verbs, every scope all, the client verbs.
        let theirs = SessionID(rawValue: "S-operator")
        _ = try await operatorClient.openLease(ControlLeaseOpen(sessionID: theirs, backend: .claudeCode))
        #expect(await Self.code { try await guest.sendInput(theirs, AgentInput(text: "x")) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.stopSession(theirs) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.sessionEvents(theirs) } == .clientNotApproved)
        #expect(
            await Self.code { _ = try await guest.openLease(ControlLeaseOpen(sessionID: theirs, backend: .codex)) }
                == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.pairingRequests() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.pairedDevices() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.openPairingWindow() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.sessions(scope: .all) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.approvals(scope: .all) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.clients() } == .clientNotApproved)
        // An unknown session is still an unknown session, not a refusal.
        #expect(
            await Self.code { try await guest.sendInput(SessionID(rawValue: "S-none"), AgentInput(text: "x")) }
                == .unknownSession)

        // The operator lists it and approves it; the open connection picks the rights up at once.
        let listed = try await operatorClient.clients()
        #expect(listed.map(\.name).contains("com.example.guest"))
        #expect(listed.first { $0.clientID == guestID }?.connections == 1)
        let approved = try await operatorClient.approveClient(
            guestID, rights: [.sessionsOwn, .sessionsAll, .pairingAdmin])
        #expect(approved.state == .approved)
        #expect(Set(try await guest.sessions(scope: .all).map(\.sessionID)) == [own, theirs])
        #expect(try await guest.sessions().map(\.sessionID) == [own])
        #expect(try await guest.pairedDevices().isEmpty)
        #expect(try await guest.stopSession(theirs))

        // The client verbs stay the daemon user's, even for an operator right on another uid.
        _ = try await operatorClient.approveClient(guestID, rights: [.operator])
        #expect(await Self.code { _ = try await guest.clients() } == .clientNotApproved)
        // Rights are checked by name.
        #expect(
            await Self.code { _ = try await operatorClient.approveClient(guestID, rights: ["sessions.everything"]) }
                == .invalidRequest)
    }

    @Test("legacy names keep today's behaviour for the daemon's user and are pending for another uid")
    func legacyNames() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let script = try await Self.connect(configuration, peers, as: Self.me, name: "hydrangead control")
        defer { script.close() }
        #expect(script.welcome.client?.name == "legacy.hydrangead-control")
        #expect(script.welcome.client?.state == .approved)
        // A legacy client does not take the bootstrap: the first named client still does.
        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        #expect(operatorClient.welcome.client?.state == .approved)
        let second = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.second")
        defer { second.close() }
        #expect(second.welcome.client?.state == .pending)

        // The legacy script lists every session with no scope, as before T1.
        _ = try await operatorClient.openLease(
            ControlLeaseOpen(sessionID: SessionID(rawValue: "S-op"), backend: .claudeCode))
        #expect(try await script.sessions().map(\.sessionID) == [SessionID(rawValue: "S-op")])
        #expect(try await operatorClient.sessions().map(\.sessionID) == [SessionID(rawValue: "S-op")])
        #expect(try await second.sessions().isEmpty)

        let groupScript = try await Self.connect(configuration, peers, as: Self.guest, name: "a script")
        defer { groupScript.close() }
        #expect(groupScript.welcome.client?.name == "legacy.a-script")
        #expect(groupScript.welcome.client?.state == .pending)
        #expect(try await groupScript.sessions().isEmpty)
    }

    @Test("revoke closes the client's connections, releases its leases and refuses its hello")
    func revoke() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let first = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        let second = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        #expect(first.welcome.client?.clientID == second.welcome.client?.clientID)
        let session = SessionID(rawValue: "S-revoked")
        let lease = try await first.openLease(ControlLeaseOpen(sessionID: session, backend: .claudeCode))
        let token = try ToolEndpointLeaseCoding.decode(lease.lease).token
        #expect(await daemon.toolServer.session(forToken: token) == session)

        // An operator cannot lock itself out.
        let operatorID = try #require(operatorClient.welcome.client?.clientID)
        #expect(await Self.code { _ = try await operatorClient.revokeClient(operatorID) } == .invalidRequest)

        let revoked = try await operatorClient.revokeClient("com.example.guest")
        #expect(revoked.revoked)
        #expect(revoked.closedConnections == 2)
        #expect(revoked.releasedLeases == 1)
        #expect(await daemon.toolServer.session(forToken: token) == nil)
        #expect(try await operatorClient.sessions(scope: .all).first { $0.sessionID == session }?.state == .finished)
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await first.ping() }
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await second.ping() }
        #expect(
            await Self.code {
                _ = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
            } == .clientNotApproved)
        #expect(try await operatorClient.clients().first { $0.name == "com.example.guest" }?.state == .revoked)
        // Revoking again changes nothing.
        #expect(try await operatorClient.revokeClient("com.example.guest").revoked == false)

        // Approval lets it back in.
        _ = try await operatorClient.approveClient("com.example.guest")
        let back = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { back.close() }
        #expect(back.welcome.client?.state == .approved)
        #expect(back.welcome.client?.rights == [.sessionsOwn, .meshDispatch])
    }

    @Test("an approval is offered to its session's client and to operators, and the first answer wins")
    func approvalRouting() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let owner = try await Self.connect(configuration, peers, as: Self.me, name: "com.example.owner")
        defer { owner.close() }
        let bystander = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.bystander")
        defer { bystander.close() }

        let session = SessionID(rawValue: "S-approve")
        let lease = try await owner.openLease(ControlLeaseOpen(sessionID: session, backend: .claudeCode))
        let token = try ToolEndpointLeaseCoding.decode(lease.lease).token
        let tools = TestHTTPClient(target: .unix(configuration.toolSocketPath))
        func ask(_ id: Int) -> Task<TestHTTPClient.Response, any Error> {
            Task {
                try await tools.post(
                    "/mcp",
                    json: #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"make test"}}}}"#,
                    bearer: token)
            }
        }

        let call = ask(1)
        #expect(await HydrangeadDaemonTests.eventually { ((try? await owner.approvals()) ?? []).count == 1 })
        let card = try #require(try await owner.approvals().first)
        #expect(card.sessionID == session)
        // Routed to the operator by default; never to the bystander.
        #expect(try await operatorClient.approvals().map(\.id) == [card.id])
        #expect(try await operatorClient.approvals(scope: .own).isEmpty)
        #expect(try await bystander.approvals().isEmpty)
        #expect(await Self.code { _ = try await bystander.resolveApproval(card.id, .allow()) } == .clientNotApproved)
        // The owner answers first; the operator's later answer is told so.
        #expect(try await owner.resolveApproval(card.id, .allow()) == .resolved)
        #expect(try await operatorClient.resolveApproval(card.id, .deny(reason: "late")) == .alreadyResolved)
        _ = try await call.value

        // And an operator may answer one itself.
        let second = ask(2)
        #expect(await HydrangeadDaemonTests.eventually { ((try? await operatorClient.approvals()) ?? []).count == 1 })
        let next = try #require(try await operatorClient.approvals().first)
        #expect(try await operatorClient.resolveApproval(next.id, .deny(reason: "no")) == .resolved)
        #expect(try await owner.resolveApproval(next.id, .allow()) == .alreadyResolved)
        _ = try await second.value
        #expect(try await owner.releaseLease(token: token))
    }

    @Test("a connection past its parked sessionEvents cap answers busy; another connection still parks")
    func busyEventQueue() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let (daemon, configuration, root) = HydrangeadSessionTests.daemon(
            agents: agents, executables: ["codexExec": codex])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "org.example.reader")
        defer { client.close() }
        // An idle session: its log exists and stays empty, so every read parks.
        let id = try await client.startSession(
            ControlSessionStart(backend: .codexExec, workdir: agents.url.path))

        let cap = HydrangeadClientLimits.standard.maxLongPollsPerConnection
        var parked: [Task<ControlSessionEvents, any Error>] = []
        for _ in 0..<cap {
            parked.append(Task { try await client.sessionEvents(id, after: 0, waitSeconds: 30) })
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await Self.code { _ = try await client.sessionEvents(id, after: 0, waitSeconds: 30) } == .busy)
        // A read that does not wait is no long-poll.
        #expect(try await client.sessionEvents(id, after: 0).events.isEmpty)
        // The cap is the connection's: the same client on another connection still parks.
        let other = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "org.example.reader")
        defer { other.close() }
        #expect(try await other.sessionEvents(id, after: 0, waitSeconds: 0.2).events.isEmpty)

        // The stop releases every parked reader, finished.
        #expect(try await client.stopSession(id))
        for task in parked { #expect(try await task.value.finished) }
        // And the slots are free again.
        #expect(try await client.sessionEvents(id, after: 0, waitSeconds: 0.2).finished)
    }

    @Test("client records, approvals and the spent bootstrap survive a daemon restart")
    func restart() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (first, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await first.start()
        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        let guest = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        let operatorID = try #require(operatorClient.welcome.client?.clientID)
        let guestID = try #require(guest.welcome.client?.clientID)
        _ = try await operatorClient.approveClient(guestID, rights: [.sessionsOwn, .meshView])
        guest.close()
        operatorClient.close()
        await first.stop()

        let file = (configuration.stateDirectory as NSString).appendingPathComponent("clients.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let second = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry(), peerCredentials: peers)
        try await second.start()
        defer { Task { await second.stop() } }
        let guestAgain = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { guestAgain.close() }
        #expect(guestAgain.welcome.client?.clientID == guestID)
        #expect(guestAgain.welcome.client?.state == .approved)
        #expect(guestAgain.welcome.client?.rights == [.sessionsOwn, .meshView])
        let operatorAgain = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorAgain.close() }
        #expect(operatorAgain.welcome.client?.clientID == operatorID)
        #expect(operatorAgain.welcome.client?.rights.contains(.operator) == true)
        // The bootstrap fired once, in the first run: a new named client is pending.
        let newcomer = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.newcomer")
        defer { newcomer.close() }
        #expect(newcomer.welcome.client?.state == .pending)
        let listed = try await operatorAgain.clients()
        #expect(Array(listed.map(\.clientID).prefix(2)) == [operatorID, guestID])
        #expect(listed.first { $0.clientID == guestID }?.connections == 1)
    }

    @Test("the registry's caps: clients, connections per client, parked reads; and the lease grace")
    func registryCaps() async throws {
        let counter = Counter()
        let registry = HydrangeadClientRegistry(
            path: nil, daemonUID: 1000,
            limits: HydrangeadClientLimits(
                maxClients: 2, maxConnectionsPerClient: 1, maxLongPollsPerConnection: 1, maxLongPolls: 2,
                leaseGraceSeconds: 0.1),
            makeID: { "c-\(counter.next())" })
        let op = HydrangeadPeerCredentials(uid: 1000, gid: 1000)
        let b = HydrangeadPeerCredentials(uid: 2000, gid: 2000)
        let c = HydrangeadPeerCredentials(uid: 3000, gid: 3000)
        let opConnection = FakeClientConnection()
        let opInfo = try registry.admit(
            peer: op, declared: "org.example.operator", clientVersion: nil, executable: nil,
            connection: opConnection)
        #expect(opInfo.state == .approved)
        #expect(throws: ControlError.self) {
            _ = try registry.admit(
                peer: op, declared: "org.example.operator", clientVersion: nil, executable: nil,
                connection: FakeClientConnection())
        }
        let bConnection = FakeClientConnection()
        let bInfo = try registry.admit(
            peer: b, declared: "com.example.b", clientVersion: "2", executable: "/bin/b",
            connection: bConnection)
        #expect(bInfo.state == .pending && bInfo.executable == "/bin/b")

        // Parked reads: one per connection, two in all.
        try registry.beginLongPoll(on: opConnection)
        #expect(throws: ControlError.self) { try registry.beginLongPoll(on: opConnection) }
        try registry.beginLongPoll(on: bConnection)
        #expect(registry.openLongPolls == 2)
        registry.endLongPoll(on: opConnection)
        #expect(registry.openLongPolls == 1)

        // A third client past maxClients: busy while the pending one is connected, then it evicts it.
        do {
            _ = try registry.admit(
                peer: c, declared: "com.example.c", clientVersion: nil, executable: nil,
                connection: FakeClientConnection())
            Issue.record("a client past the cap was admitted")
        } catch let error as ControlError {
            #expect(error.code == .busy)
        }

        // B leases, leaves: past the grace its lease is handed back for release.
        let released = Released()
        registry.graceExpired = { tokens in released.add(tokens) }
        registry.recordLease(token: "T-b", session: SessionID(rawValue: "S-b"), by: bInfo.clientID)
        registry.disconnected(bConnection)
        #expect(registry.openLongPolls == 0, "a closed connection's parked reads are uncounted")
        #expect(await HydrangeadDaemonTests.eventually { released.tokens == ["T-b"] })
        #expect(registry.leases(of: bInfo.clientID).isEmpty)

        let cInfo = try registry.admit(
            peer: c, declared: "com.example.c", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        #expect(cInfo.state == .pending)
        #expect(!registry.list().contains { $0.clientID == bInfo.clientID }, "the idle pending client was evicted")

        // A client that comes back within the grace keeps its leases.
        let opLeaving = opConnection
        registry.recordLease(token: "T-op", session: SessionID(rawValue: "S-op"), by: opInfo.clientID)
        registry.disconnected(opLeaving)
        _ = try registry.admit(
            peer: op, declared: "org.example.operator", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        try await Task.sleep(for: .milliseconds(400))
        #expect(registry.leases(of: opInfo.clientID) == ["T-op"])
    }

    @Test("a Team ID pin is refused where it cannot be checked, and an unverifiable pin refuses the hello")
    func teamIDPin() throws {
        let registry = HydrangeadClientRegistry(
            path: nil, daemonUID: 1000, verifyTeamID: { _, _ in false })
        let me = HydrangeadPeerCredentials(uid: 1000, gid: 1000)
        let other = HydrangeadPeerCredentials(uid: 2000, gid: 2000)
        let operatorInfo = try registry.admit(
            peer: me, declared: "org.example.operator", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        let pinned = try registry.admit(
            peer: other, declared: "com.example.signed", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        if HydrangeadCodeSignature.canVerify {
            _ = try registry.approve(pinned.clientID, rights: nil, teamID: "ABCDE12345", by: operatorInfo.clientID)
            do {
                _ = try registry.admit(
                    peer: other, declared: "com.example.signed", clientVersion: nil, executable: nil,
                    connection: FakeClientConnection())
                Issue.record("a connection failing its Team ID pin was admitted")
            } catch let error as ControlError {
                #expect(error.code == .clientNotApproved)
            }
        } else {
            do {
                _ = try registry.approve(pinned.clientID, rights: nil, teamID: "ABCDE12345", by: operatorInfo.clientID)
                Issue.record("a Team ID pin was accepted where it cannot be checked")
            } catch let error as ControlError {
                #expect(error.code == .invalidRequest)
            }
        }
        #expect(throws: ControlError.self) {
            _ = try registry.approve(pinned.clientID, rights: nil, teamID: "lowercase!", by: operatorInfo.clientID)
        }
    }

    @Test("the live welcome and clients replies round-trip the codecs, and the corpus vectors decode")
    func fixtureRoundTrip() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { client.close() }
        #expect(
            client.welcome.verbs.suffix(8)
                == [
                    "clients", "clientApprove", "clientRevoke", "meshPeers", "meshSessions",
                    "meshTranscript", "meshPresence", "meshDiff",
                ])
        let replies: [ControlReplyFrame] = [
            ControlReplyFrame(id: 0, reply: .welcome(client.welcome)),
            ControlReplyFrame(id: 1, reply: .clients(ControlClients(clients: try await client.clients()))),
        ]
        for frame in replies {
            #expect(try ControlCodec.decodeReply(ControlCodec.encode(frame)) == frame)
            let json = try ProtocolJSON.encode(frame, wireDialect: HydrangeadControlAPI.wireDialect)
            #expect(try ProtocolJSON.decode(ControlReplyFrame.self, from: json) == frame)
        }

        // The corpus: each new vector decodes to its tag and re-encodes to the same bytes.
        let corpus = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/hydrangead-control/v1")
        let encoder = CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect)
        for name in ["welcome", "clients", "clientApproved", "clientRevoked"] {
            let hex = try String(
                contentsOf: corpus.appendingPathComponent("reply/\(name).cbor.hex"), encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let frame = try ControlCodec.decodeReply(Self.bytes(hex))
            #expect(frame.reply.tag == name)
            #expect(Self.hex(try encoder.encode(frame)) == hex)
        }
        for name in ["clients", "clientApprove", "clientRevoke"] {
            let hex = try String(
                contentsOf: corpus.appendingPathComponent("request/\(name).cbor.hex"), encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let frame = try ControlCodec.decodeRequest(Self.bytes(hex))
            #expect(frame.request.tag == name)
            #expect(Self.hex(try encoder.encode(frame)) == hex)
        }
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func bytes(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return Data(bytes)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    final class Released: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ tokens: [String]) { lock.withLock { all += tokens } }
        var tokens: [String] { lock.withLock { all } }
    }
}
