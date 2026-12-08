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
}
