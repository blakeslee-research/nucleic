import Foundation
import HydrangeaProtocol
import HydrangeadControl

/// The corpus's representative frames, one per tag, in `ControlRequest.tags` / `ControlReply.tags`
/// order. Every optional a body has is set in at least one vector so its key is pinned.
enum ControlFixtureVectors {
    static let at = Date(timeIntervalSinceReferenceDate: 813_000_000)
    static let session = SessionID(rawValue: "6F0D1C2B-0000-4000-8000-0000000000D1")
    static let approval = ApprovalID(rawValue: "approval-1")
    static let window = "3B0A9C1E-0000-4000-8000-00000000AA01"
    static let pairingRequest = "3B0A9C1E-0000-4000-8000-00000000BB02"
    static let token = "00000000-0000-4000-8000-0000000000D1"

    static let peer = ControlPeer(uid: 1000, gid: 1000, pid: 4242, grant: .sameUser)

    // Node tenancy T1: the client registry. `hello`'s free-form "hydrangead control" resolves to a
    // legacy name, which the daemon's own user holds with the operator rights.
    static let operatorRights: [ControlClientRight] = [
        .sessionsOwn, .sessionsAll, .meshView, .meshDispatch, .runnerAdmin, .credentialsStatus,
        .pairingAdmin, .operator,
    ]
    static let legacyClient = ControlClientInfo(
        clientID: "c-0a1b2c3d4e5f", name: "legacy.hydrangead-control", state: .approved,
        rights: operatorRights, uid: 1000, gid: 1000, pid: 4242, executable: "/usr/bin/hydrangead",
        firstSeenAt: at, lastSeenAt: at.addingTimeInterval(60))
    static let agentClient = ControlClientInfo(
        clientID: "c-3f2a9b1c0d4e", name: "com.example.agent", state: .pending,
        rights: [.sessionsOwn], uid: 1001, gid: 1001, pid: 5150, executable: "/opt/example/agent",
        clientVersion: "1.4.2", firstSeenAt: at.addingTimeInterval(30),
        lastSeenAt: at.addingTimeInterval(90), connections: 2)
    static var approvedAgent: ControlClientInfo {
        var client = agentClient
        client.state = .approved
        client.rights = [.sessionsOwn, .meshView, .meshDispatch]
        client.teamID = "ABCDE12345"
        return client
    }
    static var listedLegacyClient: ControlClientInfo {
        var client = legacyClient
        client.connections = 1
        return client
    }

    static let leaseDocument: JSONValue = [
        "blockedNatives": [], "hookEnv": [:],
        "mcpConfigJSON": .string(
            #"{"mcpServers":{"hydrangea":{"headers":{"Authorization":"Bearer \#(token)"},"type":"http","url":"http://127.0.0.1:41000/mcp"}}}"#),
        "serverName": "hydrangea", "servers": [], "skipped": [], "token": .string(token),
        "tokenEnvVar": "HYDRANGEA_MCP_TOKEN",
        "tools": [
            [
                "approvalGated": false, "longRunning": false, "name": "approve",
                "qualifiedName": "mcp__hydrangea__approve", "replacesNative": [],
            ]
        ],
        "unattended": false, "url": "http://127.0.0.1:41000/mcp", "version": 1,
    ]

    static let requests: [ControlRequestFrame] = [
        .init(id: 0, request: .hello(ControlHello(client: "hydrangead control"))),
        .init(id: 1, request: .ping),
        .init(id: 2, request: .status),
        .init(id: 3, request: .check),
        .init(
            id: 4,
            request: .leaseOpen(ControlLeaseOpen(sessionID: session, backend: .claudeCode, placement: "host"))),
        .init(id: 5, request: .leaseRelease(ControlLeaseRelease(token: token))),
        .init(id: 6, request: .approvals),
        .init(
            id: 7,
            request: .approvalResolve(
                ControlApprovalResolve(
                    approvalID: approval,
                    decision: .allow(updatedInput: ["command": "make test -j2"]),
                    responder: "operator"))),
        .init(id: 8, request: .pairingOpen),
        .init(id: 9, request: .pairingClose(ControlPairingClose(windowID: window))),
        .init(id: 10, request: .pairingRequests),
        .init(id: 11, request: .pairingRespond(ControlPairingRespond(requestID: pairingRequest, approve: true))),
        .init(id: 12, request: .pairingJoin(ControlPairingJoin(code: "hydrangea-pair:v1:example"))),
        .init(id: 13, request: .pairedDevices),
        .init(id: 14, request: .pairedDeviceRevoke(ControlDeviceRevoke(deviceID: "device-b"))),
        .init(id: 15, request: .sessions),
        .init(
            id: 16,
            request: .sessionStart(
                ControlSessionStart(
                    sessionID: session, backend: .codex, input: AgentInput(text: "run the tests"),
                    workdir: "/srv/work", model: "gpt-6", effort: "high"))),
        .init(
            id: 17,
            request: .sessionInput(
                ControlSessionInput(
                    sessionID: session,
                    input: AgentInput(parts: [.text("continue"), .context(label: "note", body: "ci is red")])))),
        .init(id: 18, request: .sessionStop(ControlSessionStop(sessionID: session))),
        .init(
            id: 19,
            request: .sessionEvents(
                ControlSessionEventsRequest(
                    sessionID: session, after: 12, waitSeconds: 25, limit: 100))),
        .init(id: 20, request: .clients),
        .init(
            id: 21,
            request: .clientApprove(
                ControlClientApprove(
                    clientID: "c-3f2a9b1c0d4e", rights: [.sessionsOwn, .meshView, .meshDispatch],
                    teamID: "ABCDE12345"))),
        .init(id: 22, request: .clientRevoke(ControlClientRevoke(clientID: "c-3f2a9b1c0d4e"))),
    ]

    static let replies: [ControlReplyFrame] = [
        .init(
            id: 0,
            reply: .welcome(
                ControlWelcome(
                    version: 1, daemon: "hydrangead 0.2.0 (D1 slice 2, shell-only)",
                    hostID: "host-a", hostName: "build-01",
                    verbs: Array(ControlRequest.tags.dropFirst()), peer: peer,
                    client: legacyClient))),
        .init(id: 1, reply: .pong),
        .init(
            id: 2,
            reply: .status(
                ControlStatus(
                    daemon: "hydrangead 0.2.0 (D1 slice 2, shell-only)", hostID: "host-a",
                    hostName: "build-01", rung: "shellOnly", activeLeases: 1, activeSessions: 2,
                    plugins: [
                        ControlPlugin(backend: .claudeCode, availability: .notInstalled),
                        ControlPlugin(backend: .codex, availability: .installed),
                    ],
                    node: ControlNodeStatus(
                        running: true, profile: "headless", kind: "cloud", transports: ["lan"],
                        server: "running", client: "running", pairingWindowOpen: true,
                        pendingPairings: 1, pairedDevices: 2,
                        problems: ["durability: durabilityUnavailable: no projects"]),
                    rungBlocker: "the host kernel's gate accepts only PID 1: boot it with "
                        + "hydrangeaos_gate.writer=<this service's cgroup>"))),
        .init(id: 3, reply: .check(ControlCheckReport(text: "hydrangead check\nhost: build-01\n"))),
        .init(id: 4, reply: .lease(ControlLease(lease: leaseDocument, socketPath: "/run/hydrangead/tools.sock"))),
        .init(id: 5, reply: .leaseReleased(ControlLeaseReleased(released: true))),
        .init(
            id: 6,
            reply: .approvals(
                ControlApprovals(approvals: [
                    ApprovalRequest(
                        id: approval, sessionID: session, toolCallID: "call-1", toolName: "Bash",
                        input: ["command": "make test"], title: "Run: make test", risk: .execute,
                        suggested: .deny(reason: "network"), createdAt: at)
                ]))),
        .init(id: 7, reply: .approvalResolved(ControlApprovalResolved(outcome: .resolved))),
        .init(
            id: 8,
            reply: .pairingWindow(
                ControlPairingWindow(windowID: window, code: "hydrangea-pair:v1:example", openedAt: at))),
        .init(id: 9, reply: .done),
        .init(
            id: 10,
            reply: .pairingRequests(
                ControlPairingRequests(requests: [
                    ControlPairingRequest(
                        requestID: pairingRequest, deviceID: "device-b", label: "lab-02",
                        staticPublicKey: String(repeating: "ab", count: 32), requestedAt: at,
                        deadline: at.addingTimeInterval(120))
                ]))),
        .init(id: 11, reply: .pairingResponded(ControlPairingResponded(settled: true))),
        .init(
            id: 12,
            reply: .pairingJoined(
                ControlPairingJoined(
                    peer: ControlMeshPeer(
                        deviceID: "host-a", label: "build-01", kind: .cloud, connected: true,
                        grantedScope: .control)))),
        .init(
            id: 13,
            reply: .pairedDevices(
                ControlPairedDevices(devices: [
                    ControlPairedDevice(
                        deviceID: "device-b", label: "lab-02", kind: .cloud, scope: .control,
                        pairedAt: at, lastSeenAt: at.addingTimeInterval(60))
                ]))),
        .init(id: 14, reply: .pairedDeviceRevoked(ControlDeviceRevoked(revoked: true))),
        .init(
            id: 15,
            reply: .sessions(
                ControlSessions(sessions: [
                    ControlSession(
                        sessionID: session, backend: .codex, state: .unavailable, startedAt: at,
                        finishedAt: nil),
                    ControlSession(
                        sessionID: SessionID(rawValue: "S-2"), backend: .claudeCode, state: .finished,
                        startedAt: at, finishedAt: at.addingTimeInterval(30)),
                ]))),
        .init(id: 16, reply: .sessionStarted(ControlSessionStarted(sessionID: session))),
        .init(id: 17, reply: .inputAccepted),
        .init(id: 18, reply: .sessionStopped(ControlSessionStopped(stopped: true))),
        .init(id: 16, reply: .error(.notInstalled(.codex, session: session))),
        .init(
            id: 19,
            reply: .sessionEvents(
                ControlSessionEvents(
                    sessionID: session,
                    events: [
                        ControlSessionEvent(
                            cursor: 13,
                            event: AgentEvent(
                                sessionID: session, seq: 3, at: at, backend: .codexExec,
                                nativeType: "item.completed",
                                kind: .assistantText(
                                    TextChunk(messageID: "m-1", text: "pong", isPartial: false)))),
                        ControlSessionEvent(
                            cursor: 14,
                            event: AgentEvent(
                                sessionID: session, seq: 4, at: at, backend: .codexExec,
                                nativeType: nil,
                                kind: .runFinished(RunFinished(outcome: .completed)))),
                    ],
                    next: 14, finished: true, missed: 2))),
        .init(id: 20, reply: .clients(ControlClients(clients: [listedLegacyClient, agentClient]))),
        .init(id: 21, reply: .clientApproved(ControlClientApproved(client: approvedAgent))),
        .init(
            id: 22,
            reply: .clientRevoked(
                ControlClientRevoked(revoked: true, closedConnections: 2, releasedLeases: 1))),
    ]
}
