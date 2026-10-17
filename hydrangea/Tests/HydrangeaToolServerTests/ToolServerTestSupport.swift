import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaces

enum ToolServerFixtures {
    static let identity = ToolServerIdentity(serverName: "acme", tokenEnvVar: "ACME_MCP_TOKEN")
    static let session = SessionID(rawValue: "6F0D1C2B-0000-4000-8000-0000000000D1")

    static func request(
        _ placement: WorkspacePlacement = .host, backend: BackendID = .claudeCode,
        session: SessionID = session
    ) -> ToolEndpointRequest {
        ToolEndpointRequest(
            sessionID: session, backend: backend, placement: placement,
            grants: PlatformToolGrants(), extensions: RunExtensions())
    }

    static func container(_ name: String = "acme-6f0d1c2b") -> WorkspacePlacement {
        .container(
            ContainerSpec(
                name: name, image: "img", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
                agentHomeStaging: "/s", agentHomeWritable: "/h", role: .sessionContainer))
    }

    /// A short socket path (sun_path is 108 bytes) under the system temp directory.
    static func socketPath(_ tag: String = UUID().uuidString.prefix(8).lowercased()) -> String {
        "/tmp/hts-\(tag).sock"
    }

    /// A counter-backed token source, so leases are predictable.
    static func tokens(prefix: String = "tok") -> @Sendable () -> String {
        let counter = Counter()
        return { "\(prefix)-\(counter.next())" }
    }

    static func server(
        tools: [HostTool] = [], guestBridgePort: UInt16? = nil,
        broker: (any HydrangeaApprovalBroker)? = nil,
        policy: (any HydrangeaApprovalPolicy)? = nil,
        extras: @escaping @Sendable (ToolEndpointRequest, ToolServerLeaseAddress) -> ToolServerLeaseExtras = { _, _ in ToolServerLeaseExtras() },
        tokenSource: @escaping @Sendable () -> String = tokens()
    ) throws -> ToolEndpointServer {
        var approvals: (@Sendable (SessionID) -> any HydrangeaApprovalBroker)?
        if let broker {
            approvals = { @Sendable _ in broker }
        }
        return ToolEndpointServer(
            configuration: ToolServerConfiguration(
                identity: identity, guestBridgePort: guestBridgePort,
                sseKeepaliveInterval: .milliseconds(20), tokenSource: tokenSource,
                leaseExtras: extras, approvals: approvals, approvalPolicy: policy),
            tools: try HostToolRegistry(tools))
    }

    /// Poll `condition` until it holds or `timeout` passes.
    static func eventually(
        timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    static func rpc(_ method: String, id: Int = 1, params: String = "{}") -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#
    }

    /// The tool result's first text block, parsed.
    static func toolText(_ response: TestHTTPClient.Response) -> [String: Any]? {
        guard let result = response.json?["result"] as? [String: Any],
            let content = result["content"] as? [[String: Any]],
            let text = content.first?["text"] as? String
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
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

/// A table policy for tests: every tool `.execute`, titled by name.
struct TestPolicy: HydrangeaApprovalPolicy {
    func risk(toolName: String, input: JSONValue) -> Risk { .execute }
    func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
}

/// Collects values a callback hands over from another task.
final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func append(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

typealias EventLog = Recorder<AgentEvent.Kind>
