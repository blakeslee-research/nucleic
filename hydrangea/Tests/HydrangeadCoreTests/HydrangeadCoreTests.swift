import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import HydrangeadCore
import Testing

@Suite(.serialized) struct HydrangeadDaemonTests {
    static func temporaryConfiguration() -> (HydrangeadConfiguration, String) {
        let root = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        let configuration = HydrangeadConfiguration(
            hostName: "test-host", stateDirectory: root + "/state", runtimeDirectory: root + "/run",
            naming: .init(prefix: "hydtest"))
        return (configuration, root)
    }

    static func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("with legacyV0, a client leases over the v0 socket and round-trips an approval over the tool socket")
    func endToEnd() async throws {
        var (configuration, root) = Self.temporaryConfiguration()
        configuration.control.legacyV0 = true
        defer { try? FileManager.default.removeItem(atPath: root) }
        let daemon = HydrangeadDaemon(configuration: configuration)
        try await daemon.start()
        #expect(daemon.startedNode != nil)
        let attributes = try FileManager.default.attributesOfItem(atPath: configuration.runtimeDirectory)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let control = TestHTTPClient(target: .unix(configuration.legacyControlSocketPath))
        let tools = TestHTTPClient(target: .unix(configuration.toolSocketPath))

        let status = try await control.get("/v0/status")
        #expect(status.json?["api"] as? String == "hydrangead-control/v0")
        #expect(status.json?["rung"] as? String == "shellOnly")

        let leased = try await control.post(
            "/v0/leases", json: #"{"sessionID":"S-1","backend":"claudeCode"}"#)
        #expect(leased.status == 200)
        let leaseJSON = try #require(leased.json?["lease"] as? [String: Any])
        #expect(leased.json?["socketPath"] as? String == configuration.toolSocketPath)
        let lease = try ToolEndpointLeaseCoding.decode(
            JSONValue(parsing: JSONSerialization.data(withJSONObject: leaseJSON)))
        #expect(lease.serverName == "hydrangea")
        #expect(lease.tools.map(\.qualifiedName) == ["mcp__hydrangea__approve"])
        #expect(await daemon.sessions.activeCount == 1)

        let call = Task {
            try await tools.post(
                "/mcp",
                json: #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"ls"}}}}"#,
                bearer: lease.token)
        }
        var pendingID: String?
        #expect(
            await Self.eventually {
                let listed = try? await control.get("/v0/approvals")
                return ((listed?.json?["approvals"] as? [[String: Any]]) ?? []).count == 1
            })
        let listed = try await control.get("/v0/approvals")
        let approval = try #require((listed.json?["approvals"] as? [[String: Any]])?.first)
        #expect(approval["toolName"] as? String == "Bash")
        #expect(approval["sessionID"] as? String == "S-1")
        pendingID = approval["id"] as? String
        let resolved = try await control.post(
            "/v0/approvals/resolve", json: #"{"id":"\#(try #require(pendingID))","decision":"allow"}"#)
        #expect(resolved.json?["outcome"] as? String == "resolved")
        let reply = try await call.value
        let result = try #require(reply.json?["result"] as? [String: Any])
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text == #"{"behavior":"allow","updatedInput":{"command":"ls"}}"#)

        let released = try await control.post("/v0/leases/release", json: #"{"token":"\#(lease.token)"}"#)
        #expect(released.json?["released"] as? Bool == true)
        #expect(try await tools.post("/mcp", json: "{}", bearer: lease.token).status == 401)
        #expect(await daemon.sessions.activeCount == 0)

        await daemon.stop()
        #expect(!FileManager.default.fileExists(atPath: configuration.toolSocketPath))
        #expect(!FileManager.default.fileExists(atPath: configuration.controlSocketPath))
        #expect(!FileManager.default.fileExists(atPath: configuration.legacyControlSocketPath))
    }

    @Test("supervision escalates to SIGKILL when SIGTERM is ignored")
    func escalation() async throws {
        let launcher = HydrangeadHostLauncher()
        // The shell itself blocks (on its open stdin), so no child outlives it holding the pipes.
        let handle = try await launcher.launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", "trap '' TERM; echo ready; read line"], cwd: "",
                stdinMode: .pipe))
        var iterator = handle.stdoutLines.makeAsyncIterator()
        _ = try await iterator.next()
        let started = ContinuousClock.now
        await HydrangeadProcessSupervision().terminate(handle, tree: false, graceNanos: 200_000_000)
        let status = await handle.wait()
        #expect(status == 9)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}
