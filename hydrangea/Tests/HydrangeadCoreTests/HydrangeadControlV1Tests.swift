import Foundation
import HydrangeaNode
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

/// A peer the kernel did not report: what tests use to stand for another user.
struct FixedPeerCredentials: HydrangeadPeerCredentialSource {
    let peer: HydrangeadPeerCredentials?
    func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials? { peer }
}

@Suite struct HydrangeadControlAuthTests {
    @Test("the daemon's user, a primary or supplementary allowed group are admitted; others are not")
    func grants() {
        let authorizer = HydrangeadControlAuthorizer(daemonUID: 1000, allowedGIDs: [50])
        #expect(authorizer.grant(.init(uid: 1000, gid: 1000)) == .sameUser)
        #expect(authorizer.grant(.init(uid: 2000, gid: 50)) == .group)
        #expect(authorizer.grant(.init(uid: 2000, gid: 2000, groups: [7, 50])) == .group)
        #expect(authorizer.grant(.init(uid: 2000, gid: 2000, groups: [7])) == nil)
        #expect(authorizer.grant(.init(uid: 0, gid: 0)) == nil)
    }

    @Test("groups resolve by number or name; an unknown name is a configuration error")
    func resolve() throws {
        #expect(try HydrangeadControlAuthorizer.resolveGroup("4242") == 4242)
        #expect(throws: HydrangeadConfigurationError.self) {
            _ = try HydrangeadControlAuthorizer.resolveGroup("no-such-group-d1s2")
        }
    }

    @Test("the kernel reports this process as the peer of its own connection")
    func systemCredentials() throws {
        var fds: [Int32] = [-1, -1]
        #if canImport(Glibc)
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds) == 0)
        #else
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        #endif
        defer {
            close(fds[0])
            close(fds[1])
        }
        let peer = try #require(HydrangeadSystemPeerCredentials().credentials(ofConnectedSocket: fds[0]))
        #expect(peer.uid == UInt32(geteuid()))
        #expect(peer.gid == UInt32(getegid()))
        #if os(Linux)
        #expect(peer.pid == getpid())
        #endif
    }

    @Test("control and sessions read from the configuration file")
    func configuration() throws {
        let configuration = try JSONDecoder().decode(
            HydrangeadConfiguration.self,
            from: Data(
                #"{"version":1,"control":{"allowedGroups":["ops"],"legacyV0":true},"sessions":{"defaultBackend":"codex"}}"#
                    .utf8))
        #expect(configuration.control == .init(allowedGroups: ["ops"], legacyV0: true))
        #expect(configuration.sessions.defaultBackend == .codex)
        let defaults = try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(#"{"version":1}"#.utf8))
        #expect(defaults.control == .init())
        #expect(defaults.sessions.defaultBackend == .claudeCode)
        #expect(defaults.legacyControlSocketPath == "/run/hydrangead/control-v0.sock")
    }
}

@Suite(.serialized) struct HydrangeadControlV1Tests {
    static func daemon(
        _ configure: (inout HydrangeadConfiguration) -> Void = { _ in },
        peer: (any HydrangeadPeerCredentialSource)? = nil,
        plugins: HydrangeadPluginRegistry? = nil
    ) -> (HydrangeadDaemon, HydrangeadConfiguration, String) {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configure(&configuration)
        let daemon = HydrangeadDaemon(
            configuration: configuration, plugins: plugins,
            peerCredentials: peer ?? HydrangeadSystemPeerCredentials())
        return (daemon, configuration, root)
    }

    @Test("v1 end to end: handshake, status, a lease's approval round trip, sessions, pairing requests")
    func endToEnd() async throws {
        // Plugins linked without constructors, so every backend answers notInstalled; the installed
        // arm is HydrangeadSessionTests'.
        let (daemon, configuration, root) = Self.daemon(plugins: HydrangeadPluginRegistry())
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        #expect(!FileManager.default.fileExists(atPath: configuration.legacyControlSocketPath))
        let socketMode = try FileManager.default.attributesOfItem(atPath: configuration.controlSocketPath)
        #expect((socketMode[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        #expect(client.welcome.version == 1)
        #expect(client.welcome.hostName == "test-host")
        #expect(client.welcome.hostID == daemon.hostIdentifier)
        #expect(client.welcome.verbs == Array(ControlRequest.tags.dropFirst()))
        #expect(client.welcome.peer.uid == UInt32(geteuid()))
        #expect(client.welcome.peer.grant == .sameUser)
        try await client.ping()

        let status = try await client.status()
        #expect(status.rung == "shellOnly")
        #expect(status.plugins.count == 10)
        #expect(status.plugins.allSatisfy { $0.availability == .notInstalled })
        #expect(status.node.running)
        #expect(status.node.profile == "headless")
        #expect(try await client.check().contains("api hydrangead-control v1"))

        // A lease for an out-of-process plugin, and its approval answered over v1.
        let lease = try await client.openLease(
            ControlLeaseOpen(sessionID: SessionID(rawValue: "S-1"), backend: .claudeCode))
        #expect(lease.socketPath == configuration.toolSocketPath)
        let decoded = try ToolEndpointLeaseCoding.decode(lease.lease)
        #expect(decoded.tools.map(\.qualifiedName) == ["mcp__hydrangea__approve"])
        let tools = TestHTTPClient(target: .unix(configuration.toolSocketPath))
        let call = Task {
            try await tools.post(
                "/mcp",
                json: #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"make test"}}}}"#,
                bearer: decoded.token)
        }
        #expect(await HydrangeadDaemonTests.eventually { ((try? await client.approvals()) ?? []).count == 1 })
        let pending = try #require(try await client.approvals().first)
        #expect(pending.toolName == "Bash")
        #expect(pending.title == "Run: make test")
        #expect(
            try await client.resolveApproval(
                pending.id, .allow(updatedInput: ["command": "make test -j2"])) == .resolved)
        #expect(try await client.resolveApproval(pending.id, .allow()) == .alreadyResolved)
        #expect(
            try await client.resolveApproval(ApprovalID(rawValue: "no-such"), .allow()) == .unknownID)
        let reply = try await call.value
        let result = try #require(reply.json?["result"] as? [String: Any])
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text == #"{"behavior":"allow","updatedInput":{"command":"make test -j2"}}"#)

        // Input to the leased session: the daemon holds no backend for it.
        await #expect(throws: ControlError.notInstalled(.claudeCode, session: SessionID(rawValue: "S-1"))) {
            try await client.sendInput(SessionID(rawValue: "S-1"), AgentInput(text: "hi"))
        }

        // A start answers notInstalled for its backend and leaves the session unavailable.
        let started = SessionID(rawValue: "S-2")
        await #expect(throws: ControlError.notInstalled(.codex, session: started)) {
            _ = try await client.startSession(
                ControlSessionStart(sessionID: started, backend: .codex, input: AgentInput(text: "go")))
        }
        let sessions = try await client.sessions()
        #expect(sessions.map(\.sessionID) == [SessionID(rawValue: "S-1"), started])
        #expect(sessions.map(\.state) == [.leased, .unavailable])
        await #expect(throws: ControlError.notInstalled(.codex, session: started)) {
            try await client.sendInput(started, AgentInput(text: "and then"))
        }
        await #expect(throws: ControlError.self) {
            _ = try await client.startSession(ControlSessionStart(sessionID: started, backend: .grok))
        }
        #expect(try await client.stopSession(started))
        #expect(try await client.stopSession(started) == false)
        do {
            try await client.sendInput(started, AgentInput(text: "gone"))
            Issue.record("input to a stopped session succeeded")
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }

        // A peer's start through the node's control scope takes the same path.
        do {
            try await daemon.nodeControl.startChat(
                StartChatRequest(
                    projectID: ProjectID(rawValue: "P"), message: "hello", model: "grok-5",
                    useWorktree: false))
            Issue.record("a peer's start succeeded with no plugin")
        } catch let error as ControlError {
            #expect(error.code == .notInstalled)
            #expect(error.backend == .grok)
        }
        do {
            try await daemon.nodeControl.sendInput(started, AgentInput(text: "from a peer"))
            Issue.record("a peer's input to a stopped session succeeded")
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }

        // An inbound pairing request waits for the control socket's answer.
        let requestID = UUID()
        await daemon.nodeControl.inboundPairingConfirmationRequested(
            HydrangeaInboundPairingRequest(
                requestID: requestID, deviceID: "device-b", label: "lab-02",
                staticPublicKey: Data([0xAB, 0x01]), requestedAt: Date(),
                deadline: Date().addingTimeInterval(120)))
        let requests = try await client.pairingRequests()
        #expect(requests.map(\.requestID) == [requestID.uuidString])
        #expect(requests.first?.staticPublicKey == "ab01")
        #expect(try await client.status().node.pendingPairings == 1)
        #expect(try await client.respondToPairing(requestID.uuidString, approve: true))
        #expect(try await client.pairingRequests().isEmpty)
        #expect(try await client.respondToPairing(requestID.uuidString, approve: true) == false)

        // No listener is configured, so there is no code to show.
        do {
            _ = try await client.openPairingWindow()
            Issue.record("a pairing window opened with no listener")
        } catch let error as ControlError {
            #expect(error.code == .nodeUnavailable)
        }
        #expect(try await client.pairedDevices().isEmpty)

        #expect(try await client.releaseLease(token: decoded.token))
        #expect(try await client.sessions().first?.state == .finished)
    }

    @Test("requests on one connection run concurrently and are answered by id")
    func concurrency() async throws {
        let (daemon, configuration, root) = Self.daemon()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { try await client.ping() }
                group.addTask { _ = try await client.sessions() }
            }
            try await group.waitForAll()
        }
    }

    @Test("a peer neither the daemon's user nor in an allowed group is refused before it is read")
    func refusal() async throws {
        let stranger = HydrangeadPeerCredentials(uid: 4242, gid: 4242, groups: [], pid: 7)
        let (daemon, configuration, root) = Self.daemon(peer: FixedPeerCredentials(peer: stranger))
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        do {
            _ = try await HydrangeadControlClient.connect(
                path: configuration.controlSocketPath, client: "tests")
            Issue.record("a stranger was admitted")
        } catch let error as ControlError {
            #expect(error.code == .unauthorized)
            #expect(error.message.contains("uid 4242"))
        }
    }

    @Test("an allowed group admits another user and opens the socket to that group")
    func groupGrant() async throws {
        let ownGroup = UInt32(getegid())
        let member = HydrangeadPeerCredentials(uid: 4242, gid: 4242, groups: [ownGroup], pid: 7)
        let (daemon, configuration, root) = Self.daemon(
            { $0.control.allowedGroups = [String(ownGroup)] },
            peer: FixedPeerCredentials(peer: member))
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let directory = try FileManager.default.attributesOfItem(atPath: configuration.runtimeDirectory)
        #expect((directory[.posixPermissions] as? NSNumber)?.intValue == 0o710)
        #expect((directory[.groupOwnerAccountID] as? NSNumber)?.uint32Value == ownGroup)
        let socket = try FileManager.default.attributesOfItem(atPath: configuration.controlSocketPath)
        #expect((socket[.posixPermissions] as? NSNumber)?.intValue == 0o660)
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        #expect(client.welcome.peer == ControlPeer(uid: 4242, gid: 4242, pid: 7, grant: .group))
    }

    @Test("the handshake: no common version, no hello first, and an unknown verb")
    func handshake() async throws {
        let (daemon, configuration, root) = Self.daemon()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        do {
            _ = try await HydrangeadControlClient.connect(
                path: configuration.controlSocketPath, client: "tests", versions: [2])
            Issue.record("version 2 was accepted")
        } catch let error as ControlError {
            #expect(error.code == .unsupportedVersion)
        }

        let raw = try RawControlConnection(path: configuration.controlSocketPath)
        try raw.send(ControlRequestFrame(id: 5, request: .status))
        let refused = try #require(raw.receive())
        #expect(refused.id == 5)
        #expect(refused.reply.tag == "error")
        if case .error(let error) = refused.reply { #expect(error.code == .helloRequired) }
        #expect(raw.receive() == nil)

        let fresh = try RawControlConnection(path: configuration.controlSocketPath)
        try fresh.send(ControlRequestFrame(id: 0, request: .hello(ControlHello(client: "raw"))))
        #expect(fresh.receive()?.reply.tag == "welcome")
        try fresh.send(ControlRequestFrame(id: 9, request: .unknown("subscribe")))
        let unknown = try #require(fresh.receive())
        #expect(unknown.id == 9)
        if case .error(let error) = unknown.reply { #expect(error.code == .unknownVerb) }
        try fresh.sendRaw(
            CBOREncoder().encode(BadFrame(t: "sessionStop", id: 10, body: ["sessionID": 1])))
        let malformed = try #require(fresh.receive())
        #expect(malformed.id == 10)
        if case .error(let error) = malformed.reply { #expect(error.code == .malformed) }
        // The connection survives a malformed request once it has said hello.
        try fresh.send(ControlRequestFrame(id: 11, request: .ping))
        #expect(fresh.receive() == ControlReplyFrame(id: 11, reply: .pong))
    }

    @Test("stop closes connected clients and removes the socket")
    func stopClosesClients() async throws {
        let (daemon, configuration, root) = Self.daemon()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        await daemon.stop()
        #expect(!FileManager.default.fileExists(atPath: configuration.controlSocketPath))
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await client.ping() }
    }

    private struct BadFrame: Encodable {
        let t: String
        let id: UInt64
        let body: [String: Int]
    }
}

/// A frame-at-a-time client with no handshake of its own, for driving the protocol's refusals.
final class RawControlConnection {
    let socket: ControlStreamSocket
    let accumulator = ControlCodec.accumulator()
    var queued: [Data] = []

    init(path: String) throws {
        socket = try ControlStreamSocket.dial(path: path)
    }

    deinit {
        socket.shutdown()
        socket.close()
    }

    func send(_ frame: ControlRequestFrame) throws {
        try sendRaw(ControlCodec.encode(frame))
    }

    func sendRaw(_ payload: Data) throws {
        _ = socket.writeAll(ControlCodec.framed(payload))
    }

    /// The next reply, or nil once the daemon has closed the connection.
    func receive() -> ControlReplyFrame? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while queued.isEmpty {
            let count = socket.read(into: &buffer)
            guard count > 0, let frames = try? accumulator.push(Data(buffer[0..<count])) else {
                return nil
            }
            queued += frames
        }
        return try? ControlCodec.decodeReply(queued.removeFirst())
    }
}
