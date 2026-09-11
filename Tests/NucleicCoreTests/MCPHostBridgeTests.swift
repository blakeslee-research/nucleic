import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

@Suite struct MCPHostBridgeTests {
    @Test(.timeLimit(.minutes(1))) func stdioLifecycleSharingRestartAndProbe() async throws {
        guard let python3 = Self.python3Executable else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-mcp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try Self.pythonServer.write(to: script, atomically: true, encoding: .utf8)

        let config = MCPServerConfig(
            id: "python-echo",
            name: "python-echo",
            source: .nucleic,
            transport: .stdio(command: python3, args: [script.path], env: [:]),
            placement: .host)
        let bridge = MCPHostBridge(idleTimeout: 0.05)
        let scope1 = MCPBridgeScope(sessionID: UUID(), worktree: directory.path)
        let scope2 = MCPBridgeScope(sessionID: UUID(), worktree: directory.path)

        #expect(await bridge.statuses().isEmpty)
        _ = try await bridge.initialize(server: config, scope: scope1)
        let tools = try await bridge.listTools(server: config, scope: scope2)
        #expect(tools.count == 1)
        #expect(tools[0].name == "echo")
        #expect(tools[0].annotations?.readOnlyHint == true)
        var statuses = await bridge.statuses()
        #expect(statuses.count == 1)
        #expect(statuses[0].state == .running)
        #expect(Set(statuses[0].attachedSessionIDs) == [scope1.sessionID, scope2.sessionID])

        let call = try await bridge.callTool(
            server: config, scope: scope1, name: "echo", arguments: ["text": "hello"])
        #expect(call["content"]?[0]?["text"]?.stringValue == "hello")

        let oldPID = try #require(statuses[0].pid)
        _ = kill(oldPID, SIGKILL)
        #expect(await waitUntilBridge {
            await bridge.statuses().first?.state == .failed
        })
        let restartedTools = try await bridge.listTools(server: config, scope: scope1)
        #expect(restartedTools.map(\.name) == ["echo"])
        statuses = await bridge.statuses()
        #expect(statuses[0].state == .running)
        #expect(statuses[0].pid != oldPID)

        await bridge.restart(serverID: config.id)
        #expect(await bridge.statuses().first?.state == .running)

        let probed = try await bridge.probe(config: config)
        #expect(probed.0.name == "python-fixture")
        #expect(probed.1.map(\.name) == ["echo"])

        await bridge.detach(scope: scope1)
        await bridge.detach(scope: scope2)
        #expect(await waitUntilBridge(timeoutNanoseconds: 2_000_000_000) {
            await bridge.statuses().first?.state == .stopped
        })
        await bridge.shutdownAll()
    }

    /// H7: a stdio server is a real child process, launched into one project's worktree and
    /// answering `roots/list` with it, so two projects must never be handed the same one. An HTTP
    /// endpoint carries no per-project state on our side, so one instance serves everybody.
    @Test(.timeLimit(.minutes(1))) func stdioInstancesAreKeyedPerProjectButHTTPIsShared() async throws {
        let recorder = BridgeTransportRecorder()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(), transportFactory: recorder.factory)
        let stdio = MCPServerConfig(
            id: "server",
            name: "server",
            source: .nucleic,
            transport: .stdio(
                command: "/usr/bin/true", args: [],
                env: ["TOKEN": .secret(MCPSecretRef(id: "token"))]),
            placement: .host)
        let projectA = UUID()
        let projectB = UUID()
        let scopeA = MCPBridgeScope(projectID: projectA, sessionID: UUID(), worktree: "/tmp/a")
        let scopeB = MCPBridgeScope(projectID: projectB, sessionID: UUID(), worktree: "/tmp/b")

        _ = try await bridge.initialize(server: stdio, scope: scopeA)
        _ = try await bridge.initialize(server: stdio, scope: scopeB)

        #expect(recorder.count == 2)
        #expect(recorder.launchedWorktrees == ["/tmp/a", "/tmp/b"])
        // The secret is resolved into the transport's environment, never left as a reference.
        #expect(recorder.resolvedEnvironments == [["TOKEN": "s3cr3t"], ["TOKEN": "s3cr3t"]])
        let stdioStatuses = await bridge.statuses()
        #expect(Set(stdioStatuses.map(\.id)) == [
            "server#\(projectA.uuidString)", "server#\(projectB.uuidString)",
        ])
        #expect(stdioStatuses.allSatisfy { $0.attachedSessionIDs.count == 1 })

        let http = MCPServerConfig(
            id: "remote",
            name: "remote",
            source: .nucleic,
            transport: .http(url: URL(string: "https://example.invalid/mcp")!, headers: [:]),
            placement: .host)
        _ = try await bridge.initialize(server: http, scope: scopeA)
        _ = try await bridge.initialize(server: http, scope: scopeB)

        #expect(recorder.count == 3)
        let statuses = await bridge.statuses()
        #expect(statuses.count == 3)
        let remote = try #require(statuses.first { $0.serverID == "remote" })
        #expect(remote.id == "remote#global")
        #expect(Set(remote.attachedSessionIDs) == [scopeA.sessionID, scopeB.sessionID])
        await bridge.shutdownAll()
    }

    /// The automatic restart budget is three attempts inside a five-minute window, with backoff.
    /// Both the clock and the sleep are injected, so this exercises the cap without waiting for it.
    @Test(.timeLimit(.minutes(1))) func restartBudgetBacksOffThenGivesUpAndRefillsWithTime() async throws {
        let recorder = BridgeTransportRecorder()
        let clock = BridgeTestClock(start: Date(timeIntervalSince1970: 1_000_000))
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(),
            transportFactory: recorder.factory,
            now: { clock.now },
            sleeper: { clock.record(sleep: $0) })
        let config = MCPServerConfig(
            id: "flaky",
            name: "flaky",
            source: .nucleic,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .host)
        let scope = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")

        _ = try await bridge.listTools(server: config, scope: scope)
        #expect(recorder.count == 1)
        #expect(await bridge.statuses().first?.restartsExhausted == false)

        for _ in 0..<3 {
            try await failAndRelaunch(
                bridge: bridge, recorder: recorder, config: config, scope: scope)
        }
        // 1s, 2s, 4s — and the fourth would have been 4s too, had it been allowed.
        #expect(clock.sleeps == [1_000_000_000, 2_000_000_000, 4_000_000_000])
        #expect(recorder.count == 4)

        recorder.last?.die()
        #expect(await waitUntilBridge { await bridge.statuses().first?.state == .failed })
        await #expect(throws: MCPClientError.self) {
            _ = try await bridge.listTools(server: config, scope: scope)
        }
        // Nothing was launched for the refused attempt, and the status says why.
        #expect(recorder.count == 4)
        #expect(clock.sleeps.count == 3)
        let exhausted = try #require(await bridge.statuses().first)
        #expect(exhausted.restartsExhausted)
        #expect(exhausted.state == .failed)

        // Once the failures age out of the window the budget refills on its own.
        clock.advance(by: 301)
        _ = try await bridge.listTools(server: config, scope: scope)
        #expect(recorder.count == 5)
        let recovered = try #require(await bridge.statuses().first)
        #expect(recovered.state == .running)
        #expect(!recovered.restartsExhausted)
        await bridge.shutdownAll()
    }

    /// An explicit restart is the user speaking, so it re-arms the budget the automatic attempts
    /// spent rather than making them re-open the app.
    @Test(.timeLimit(.minutes(1))) func explicitRestartClearsAnExhaustedBudget() async throws {
        let recorder = BridgeTransportRecorder()
        let clock = BridgeTestClock(start: Date(timeIntervalSince1970: 2_000_000))
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(),
            transportFactory: recorder.factory,
            now: { clock.now },
            sleeper: { clock.record(sleep: $0) })
        let config = MCPServerConfig(
            id: "flaky",
            name: "flaky",
            source: .nucleic,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .host)
        let scope = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")

        _ = try await bridge.listTools(server: config, scope: scope)
        for _ in 0..<3 {
            try await failAndRelaunch(
                bridge: bridge, recorder: recorder, config: config, scope: scope)
        }
        recorder.last?.die()
        #expect(await waitUntilBridge { await bridge.statuses().first?.state == .failed })
        await #expect(throws: MCPClientError.self) {
            _ = try await bridge.listTools(server: config, scope: scope)
        }
        #expect(await bridge.statuses().first?.restartsExhausted == true)

        await bridge.restart(serverID: config.id)

        let restarted = try #require(await bridge.statuses().first)
        #expect(restarted.state == .running)
        #expect(!restarted.restartsExhausted)
        #expect(restarted.lastError == nil)
        #expect(recorder.count == 5)
        await bridge.shutdownAll()
    }

    /// The idle stop runs on the same injected sleeper as the backoff, so the real ten-minute
    /// budget is exercised without a ten-minute test. A session that comes back before it fires
    /// must cancel it — otherwise the server is pulled out from under a live attachment.
    @Test(.timeLimit(.minutes(1))) func idleTimeoutStopsAnUnattachedServerAndReattachCancelsIt() async throws {
        let recorder = BridgeTransportRecorder()
        let gate = BridgeSleepGate()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(),
            transportFactory: recorder.factory,
            now: { Date() },
            sleeper: { await gate.sleep($0) })
        let config = MCPServerConfig(
            id: "idler",
            name: "idler",
            source: .nucleic,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .host)
        let first = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")

        _ = try await bridge.listTools(server: config, scope: first)
        #expect(await bridge.statuses().first?.state == .running)

        await bridge.detach(scope: first)
        // The default idle budget, scheduled but not yet spent.
        #expect(await waitUntilBridge { gate.requested == [600_000_000_000] })
        #expect(await bridge.statuses().first?.state == .running)

        gate.release()
        #expect(await waitUntilBridge { await bridge.statuses().first?.state == .stopped })
        #expect(recorder.count == 1)

        // Round two: the same instance is re-attached while its idle stop is still parked.
        gate.rearm()
        let second = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")
        _ = try await bridge.listTools(server: config, scope: second)
        #expect(recorder.count == 2)

        await bridge.detach(scope: second)
        #expect(await waitUntilBridge { gate.requested == [600_000_000_000] })
        let third = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")
        _ = try await bridge.listTools(server: config, scope: third)

        // The parked stop wakes up to find itself cancelled and leaves the running server alone.
        gate.release()
        try await Task.sleep(nanoseconds: 100_000_000)
        let alive = try #require(await bridge.statuses().first)
        #expect(alive.state == .running)
        #expect(alive.attachedSessionIDs == [third.sessionID])
        // No relaunch: the instance the third session got is the one round two started.
        #expect(recorder.count == 2)
        await bridge.shutdownAll()
    }

    /// The bridge is the *host* bridge: a container-placed definition reaching it is a routing bug,
    /// and it says so instead of quietly launching the command on the user's Mac.
    @Test(.timeLimit(.minutes(1))) func containerPlacedServersAreRefused() async throws {
        let recorder = BridgeTransportRecorder()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(), transportFactory: recorder.factory)
        let config = MCPServerConfig(
            id: "boxed",
            name: "boxed",
            source: .mcpJSON,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .container)

        await #expect(throws: MCPClientError.protocolViolation(
            "MCPHostBridge only accepts host-placed servers"))
        {
            _ = try await bridge.initialize(
                server: config, scope: MCPBridgeScope(sessionID: UUID()))
        }
        #expect(recorder.count == 0)
        await bridge.shutdownAll()
    }

    /// Teardown and a late in-flight request race each other: the harness's MCP client can still be
    /// mid-`tools/call` when the session ends. A retired session must not be able to attach again —
    /// otherwise that late request silently revives the instance the detach was releasing, and the
    /// server lives on with nobody to stop it.
    @Test(.timeLimit(.minutes(1))) func attachAfterDetachIsRefusedUntilReregistration() async throws {
        let recorder = BridgeTransportRecorder()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(), transportFactory: recorder.factory)
        let config = MCPServerConfig(
            id: "server",
            name: "server",
            source: .nucleic,
            transport: .stdio(command: "/usr/bin/true", args: [], env: [:]),
            placement: .host)
        let scope = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")
        let other = MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w")

        _ = try await bridge.initialize(server: config, scope: scope)
        _ = try await bridge.initialize(server: config, scope: other)
        #expect(recorder.count == 1)

        await bridge.detach(scope: scope)

        await #expect(throws: MCPBridgeError.detached(scope.sessionID)) {
            _ = try await bridge.listTools(server: config, scope: scope)
        }
        await #expect(throws: MCPBridgeError.detached(scope.sessionID)) {
            _ = try await bridge.callTool(
                server: config, scope: scope, name: "echo", arguments: [:])
        }
        // The refusal is a guard, not a relaunch: nothing new was started for the retired session.
        #expect(recorder.count == 1)

        // The session that never detached is untouched by its neighbour's retirement.
        _ = try await bridge.listTools(server: config, scope: other)
        #expect(recorder.count == 1)
        #expect(await bridge.statuses().first?.attachedSessionIDs == [other.sessionID])

        // Re-registration — the only thing that clears retirement — makes the scope usable again.
        await bridge.reactivate(scope: scope)
        _ = try await bridge.listTools(server: config, scope: scope)
        #expect(recorder.count == 1)
        #expect(Set(await bridge.statuses().first?.attachedSessionIDs ?? [])
            == [scope.sessionID, other.sessionID])
        await bridge.shutdownAll()
    }

    /// `reactivate` is only about the retirement set; it must not conjure an instance or a status
    /// row for a session that has never asked for a server.
    @Test(.timeLimit(.minutes(1))) func reactivatingAnUnknownScopeIsANoOp() async throws {
        let recorder = BridgeTransportRecorder()
        let bridge = MCPHostBridge(
            secrets: StubMCPSecrets(), transportFactory: recorder.factory)
        await bridge.reactivate(scope: MCPBridgeScope(sessionID: UUID(), worktree: "/tmp/w"))
        #expect(recorder.count == 0)
        #expect(await bridge.statuses().isEmpty)
        await bridge.shutdownAll()
    }

    private static var python3Executable: String? {
        let environment = LoginShellPATH.augment(ProcessInfo.processInfo.environment)
        for directory in (environment["PATH"] ?? "").split(separator: LoginShellPATH.separator) {
            let candidate = (String(directory) as NSString).appendingPathComponent("python3")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static let pythonServer = #"""
import json
import sys

for line in sys.stdin:
    try:
        message = json.loads(line)
    except Exception as error:
        print("bad json: " + str(error), file=sys.stderr, flush=True)
        continue
    method = message.get("method")
    if "id" not in message:
        continue
    request_id = message["id"]
    if method == "initialize":
        result = {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {"listChanged": True}},
            "serverInfo": {"name": "python-fixture", "version": "1.0"}
        }
    elif method == "tools/list":
        result = {"tools": [{
            "name": "echo",
            "description": "echo input",
            "inputSchema": {"type": "object"},
            "annotations": {"readOnlyHint": True}
        }]}
    elif method == "tools/call":
        text = message.get("params", {}).get("arguments", {}).get("text", "")
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    elif method == "ping":
        result = {}
    else:
        print(json.dumps({
            "jsonrpc": "2.0", "id": request_id,
            "error": {"code": -32601, "message": "unknown method"}
        }), flush=True)
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}), flush=True)
"""#
}

/// Kills the currently-running fake server and drives one automatic restart, asserting that the
/// bridge really did launch a replacement.
private func failAndRelaunch(
    bridge: MCPHostBridge,
    recorder: BridgeTransportRecorder,
    config: MCPServerConfig,
    scope: MCPBridgeScope
) async throws {
    let before = recorder.count
    recorder.last?.die()
    #expect(await waitUntilBridge { await bridge.statuses().first?.state == .failed })
    _ = try await bridge.listTools(server: config, scope: scope)
    #expect(recorder.count == before + 1)
}

/// A server that speaks just enough MCP to be initialized and listed, and that can be killed on
/// demand by finishing its message stream — the in-process stand-in for a child that died.
private final class BridgeFakeTransport: MCPClientTransport, @unchecked Sendable {
    let messages: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation

    init() {
        var captured: AsyncStream<JSONValue>.Continuation!
        messages = AsyncStream { captured = $0 }
        continuation = captured
    }

    func start() async throws {}
    func close() async { continuation.finish() }
    func die() { continuation.finish() }

    func send(_ message: JSONValue) async throws {
        guard let method = message["method"]?.stringValue, let rawID = message["id"],
            let id = try? MCPJSONRPCID(jsonValue: rawID)
        else { return }
        switch method {
        case "initialize":
            continuation.yield(MCPJSONRPCResponse(id: id, result: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": "fake", "version": "1.0"],
            ]).jsonValue)
        case "tools/list":
            continuation.yield(MCPJSONRPCResponse(id: id, result: [
                "tools": [["name": "echo", "inputSchema": ["type": "object"]]],
            ]).jsonValue)
        default:
            continuation.yield(MCPJSONRPCResponse(
                id: id,
                error: MCPJSONRPCErrorObject(code: -32601, message: "unknown method"))
                .jsonValue)
        }
    }
}

private final class BridgeTransportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [BridgeFakeTransport] = []
    private var worktrees: [String?] = []
    private var environments: [[String: String]] = []

    var factory: MCPClientTransportFactory {
        { [self] _, scope, resolved in
            let transport = BridgeFakeTransport()
            lock.withLock {
                transports.append(transport)
                worktrees.append(scope.worktree)
                environments.append(resolved)
            }
            return transport
        }
    }

    var count: Int { lock.withLock { transports.count } }
    var last: BridgeFakeTransport? { lock.withLock { transports.last } }
    var launchedWorktrees: [String?] { lock.withLock { worktrees } }
    var resolvedEnvironments: [[String: String]] { lock.withLock { environments } }
}

/// A sleeper the test opens by hand. It records what duration was asked for — so the real budget
/// is asserted — and then waits for the test or for cancellation, never for the duration itself.
private final class BridgeSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [UInt64] = []
    private var open = false

    var requested: [UInt64] { lock.withLock { requests } }

    func release() { lock.withLock { open = true } }

    /// Close the gate again and forget the previous round's requests.
    func rearm() { lock.withLock { open = false; requests = [] } }

    func sleep(_ nanoseconds: UInt64) async {
        lock.withLock { requests.append(nanoseconds) }
        while !lock.withLock({ open }), !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

private final class BridgeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var recorded: [UInt64] = []

    init(start: Date) { date = start }

    var now: Date { lock.withLock { date } }
    var sleeps: [UInt64] { lock.withLock { recorded } }
    func advance(by seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
    func record(sleep nanoseconds: UInt64) { lock.withLock { recorded.append(nanoseconds) } }
}

private struct StubMCPSecrets: MCPSecretResolving {
    var values: [String: String] = ["token": "s3cr3t"]

    func get(_ ref: MCPSecretRef) throws -> String? { values[ref.id] }

    func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String] {
        try env.reduce(into: [:]) { result, pair in
            switch pair.value {
            case .literal(let value):
                result[pair.key] = value
            case .secret(let ref):
                guard let value = try get(ref) else {
                    throw MCPSecretStoreError.missingSecret(ref.id)
                }
                result[pair.key] = value
            }
        }
    }
}

private func waitUntilBridge(
    timeoutNanoseconds: UInt64 = 4_000_000_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}
