import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import NIOCore

/// The SDK's tool endpoint: `HydrangeaToolEndpointPort` over a token-multiplexed MCP server.
///
/// - **Transport.** Streamable-HTTP MCP on any number of listeners: one loopback TCP listener for
///   host-placed leases (bound on the first such lease), and Unix sockets the host or a workspace
///   binder adds (a container's relayed control socket, a daemon's own socket). Every listener
///   serves every lease; the bearer token picks the lease.
/// - **Session binding.** `lease` binds a fresh token to the request's session, backend and
///   placement, the plugin's callbacks, and a snapshot of the host tools offered to it. `release`
///   revokes the token and cancels its in-flight calls; `endSession` releases every lease the
///   session still holds.
/// - **Tools.** The permission prompt (`approve`) is served only when the plugin hands a
///   `permissionPrompt` callback, as the only SDK-provided tool; everything else is the host's
///   ``HostToolRegistry``. An approval-gated host tool runs only after the configured broker
///   resolves its card (``ToolServerApprovals/decide(toolName:input:toolCallID:session:broker:policy:risk:emit:now:)``).
/// - **Routes.** `POST /mcp` (JSON-RPC), `POST /pre-tool-use` (the plugin's `preToolUse` gate) and
///   `POST /shell-event` (the plugin's `shellObserved`), each bearer-gated: an unknown token gets a
///   401, which the hook programs treat as fail-closed.
///
/// The lease it returns is the same plain-value struct the port has always returned: its URL, MCP
/// document and token env var follow the shapes the plugin kit's client renderers read, pinned by
/// the `tool-endpoint-lease/v1` golden corpus.
public actor ToolEndpointServer: HydrangeaToolEndpointPort, ToolEndpointServerHandle {
    /// The permission-prompt tool's bare name.
    public static let approvalToolName = "approve"
    /// The JSON-RPC path every lease's URL names.
    public static let mcpPath = "/mcp"
    /// The pre-tool-use hook route.
    public static let preToolUsePath = "/pre-tool-use"
    /// The instrumented shell's report route.
    public static let shellEventPath = "/shell-event"

    /// One live lease.
    struct Binding: Sendable {
        let lease: ToolEndpointLease
        let context: HostToolContext
        let callbacks: ToolEndpointCallbacks
        let tools: [HostTool]
        var hostShellSocketPath: String?
        /// Unix sockets a binder bound for this lease, released with it.
        var boundSockets: Set<String> = []

        /// Whether the token has any MCP tool at all; a token with only hook routes 401s on `/mcp`.
        var servesMCP: Bool { callbacks.permissionPrompt != nil || !tools.isEmpty }
    }

    public nonisolated let configuration: ToolServerConfiguration
    private var registry: HostToolRegistry
    private var bindings: [String: Binding] = [:]
    private var loopback: ControlSocketServer?
    private var loopbackPort: UInt16?
    private var loopbackStart: Task<UInt16, Error>?
    private var unixListeners: [String: ControlSocketServer] = [:]
    /// Leases holding each binder-bound socket; the socket closes when the last one releases.
    private var socketHolders: [String: Set<String>] = [:]
    private var stopped = false

    public init(configuration: ToolServerConfiguration, tools: HostToolRegistry = HostToolRegistry())
    {
        self.configuration = configuration
        self.registry = tools
    }

    // MARK: Host surface

    /// Add a host tool. Leases taken after this call can be offered it.
    public func register(_ tool: HostTool) throws { try registry.register(tool) }

    /// The host tools registered so far, in order.
    public var registeredTools: [HostTool] { registry.tools }

    /// Leases currently held.
    public var activeLeaseCount: Int { bindings.count }

    /// Whether `token` names a live lease.
    public func hasLease(token: String) -> Bool { bindings[token] != nil }

    /// The session a live lease belongs to.
    public func session(forToken token: String) -> SessionID? { bindings[token]?.context.sessionID }

    /// The relayed control socket a workspace bound for `token`'s run, once noted.
    public func hostShellSocketPath(forToken token: String) -> String? {
        bindings[token]?.hostShellSocketPath
    }

    /// The loopback port, once a host-placed lease (or ``startLoopback()``) bound it.
    public var boundLoopbackPort: UInt16? { loopbackPort }

    /// The Unix sockets currently listening.
    public var unixSocketPaths: [String] { unixListeners.keys.sorted() }

    /// Bind the loopback listener now (idempotent), returning its port.
    @discardableResult
    public func startLoopback() async throws -> UInt16 {
        guard !stopped else { throw ToolServerError.stopped }
        if let loopbackPort, loopback?.isTCPListening == true { return loopbackPort }
        if let loopbackStart { return try await loopbackStart.value }
        let listener = loopback ?? makeListener()
        loopback = listener
        let host = configuration.loopbackHost
        let task = Task { try await listener.startTCP(host: host) }
        loopbackStart = task
        defer { loopbackStart = nil }
        let port: UInt16
        do {
            port = try await task.value
        } catch {
            throw ToolServerError.listenerDidNotBind(String(describing: error))
        }
        // A bound listener always reports a non-zero ephemeral port; 0 means it did not bind, so the
        // agent could never reach it and would stall on its first gated tool.
        guard port != 0 else { throw ToolServerError.listenerDidNotBind("port 0") }
        loopbackPort = port
        return port
    }

    /// Listen on a Unix socket at `path` too (idempotent). The socket file is created mode 0600.
    @discardableResult
    public func listen(unixSocketPath path: String) async throws -> String {
        guard !stopped else { throw ToolServerError.stopped }
        if let existing = unixListeners[path], existing.isUnixListening(at: path) { return path }
        let listener = unixListeners[path] ?? makeListener()
        unixListeners[path] = listener
        do {
            return try await listener.startUnix(path: path)
        } catch {
            unixListeners.removeValue(forKey: path)
            throw ToolServerError.listenerDidNotBind(String(describing: error))
        }
    }

    /// Stop the Unix listener at `path` and unlink its file.
    public func stopListening(unixSocketPath path: String) {
        unixListeners.removeValue(forKey: path)?.stop()
        socketHolders.removeValue(forKey: path)
    }

    public func isListening(unixSocketPath path: String) -> Bool {
        unixListeners[path]?.isUnixListening(at: path) == true
    }

    /// Stop every listener and revoke every lease. Blocked calls see their connection close.
    public func stop() {
        stopped = true
        for token in bindings.keys { cancelEverywhere(token: token) }
        bindings.removeAll()
        loopback?.stop()
        loopback = nil
        loopbackPort = nil
        for listener in unixListeners.values { listener.stop() }
        unixListeners.removeAll()
        socketHolders.removeAll()
    }

    // MARK: Binder support

    /// Bind `token`'s run to a Unix socket a workspace relays into its guest. The socket stays up
    /// while any lease that bound it is live.
    func bind(token: String, unixSocketPath path: String) async throws -> String {
        guard bindings[token] != nil else { throw ToolServerError.unknownEndpoint }
        let bound = try await listen(unixSocketPath: path)
        // The lease may have been released while the listener bound.
        guard bindings[token] != nil else {
            releaseSocket(path, from: token)
            throw ToolServerError.unknownEndpoint
        }
        bindings[token]?.boundSockets.insert(path)
        socketHolders[path, default: []].insert(token)
        return bound
    }

    /// Note the relayed control socket's host path for `token`'s run.
    func noteHostShellSocket(token: String, path: String?) {
        bindings[token]?.hostShellSocketPath = path
    }

    private func releaseSocket(_ path: String, from token: String) {
        socketHolders[path]?.remove(token)
        if socketHolders[path]?.isEmpty ?? true { stopListening(unixSocketPath: path) }
    }

    // MARK: HydrangeaToolEndpointPort

    public func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    {
        guard !stopped else { throw ToolServerError.stopped }
        let port: UInt16
        switch request.placement {
        case .host:
            port = try await startLoopback()
        case .container:
            // The guest reaches the host through its bridge; a binder binds the host end once the
            // container is up.
            guard let bridge = configuration.guestBridgePort else {
                throw ToolServerError.noGuestBridge
            }
            port = bridge
        case .vm:
            throw ToolServerError.vmPlacementHasNoEndpoint
        }
        let token = configuration.tokenSource()
        let identity = configuration.identity
        let urlHost = "127.0.0.1"
        let extras = configuration.leaseExtras(
            request, ToolServerLeaseAddress(host: urlHost, port: port, token: token))
        let offered = registry.offered(to: request)

        var tools: [AdvertisedTool] = []
        if callbacks.permissionPrompt != nil {
            tools.append(
                AdvertisedTool(
                    name: Self.approvalToolName,
                    qualifiedName: identity.qualifiedName(Self.approvalToolName),
                    approvalGated: false))
        }
        tools += offered.map { $0.advertised(in: identity) }

        let lease = ToolEndpointLease(
            token: token, url: ToolServerWire.endpointURL(host: urlHost, port: port),
            mcpConfigJSON: ToolServerWire.mcpConfigJSON(
                serverName: identity.serverName, host: urlHost, port: port, token: token,
                servers: extras.servers),
            tools: tools, hookEnv: extras.hookEnv, serverName: identity.serverName,
            tokenEnvVar: identity.tokenEnvVar, servers: extras.servers, skipped: extras.skipped,
            unattended: extras.unattended, blockedNatives: extras.blockedNatives)
        bindings[token] = Binding(
            lease: lease,
            context: HostToolContext(
                sessionID: request.sessionID, backend: request.backend,
                placement: request.placement, token: token, emit: callbacks.emit,
                cancelRun: callbacks.cancelRun),
            callbacks: callbacks, tools: offered)
        return lease
    }

    public func release(_ lease: ToolEndpointLease) async {
        revoke(token: lease.token)
    }

    public func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {}

    public func leasedServer(_ lease: ToolEndpointLease) async -> (any ToolEndpointServerHandle)? {
        bindings[lease.token] == nil ? nil : self
    }

    public func noteHostShellSocket(_ lease: ToolEndpointLease, path: String?) async {
        noteHostShellSocket(token: lease.token, path: path)
    }

    public func endSession(_ session: SessionID) async {
        for (token, binding) in bindings where binding.context.sessionID == session {
            revoke(token: token)
        }
    }

    private func revoke(token: String) {
        guard let binding = bindings.removeValue(forKey: token) else { return }
        cancelEverywhere(token: token)
        for path in binding.boundSockets { releaseSocket(path, from: token) }
    }

    private func cancelEverywhere(token: String) {
        loopback?.cancel(token: token)
        for listener in unixListeners.values { listener.cancel(token: token) }
    }

    // MARK: Serving

    private nonisolated func makeListener() -> ControlSocketServer {
        ControlSocketServer(policy: .approval) { [weak self] request, writer in
            guard let self else {
                await writer.finish(close: true)
                return
            }
            await self.serve(request, writer: writer)
        }
    }

    private func binding(forToken token: String) -> Binding? { bindings[token] }

    struct Response: Sendable {
        let status: Int
        let reason: String
        let contentType: String?
        let body: Data

        static func json(_ value: JSONValue, status: Int = 200, reason: String = "OK") -> Response
        {
            Response(
                status: status, reason: reason, contentType: "application/json",
                body: (try? value.encodedData()) ?? Data())
        }

        static let accepted = Response(status: 202, reason: "Accepted", contentType: nil, body: Data())
        static let unauthorized = Response(
            status: 401, reason: "Unauthorized", contentType: "application/json",
            body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        static let methodNotAllowed = Response(
            status: 405, reason: "Method Not Allowed", contentType: nil, body: Data())
        static let notFound = Response(status: 404, reason: "Not Found", contentType: nil, body: Data())
    }

    private nonisolated func serve(
        _ incoming: ControlSocketRequest, writer: ControlSocketResponseWriter
    ) async {
        let body: Data
        do {
            body = try await incoming.body.collect()
        } catch {
            await writer.finish(close: true)
            return
        }
        let token = incoming.bearerToken
        let binding = await binding(forToken: token)
        let message = try? JSONValue(parsing: body)
        let streams = incoming.method == "POST" && incoming.path == Self.mcpPath
            && (incoming.headers["accept"] ?? "").contains("text/event-stream")
            && binding?.servesMCP == true && message?["method"]?.stringValue == "tools/call"
        if streams, let binding, let message {
            await streamToolCall(message, binding: binding, writer: writer)
            return
        }
        let response = await respond(
            method: incoming.method, path: incoming.path, body: body, message: message,
            binding: binding)
        var headers: [(String, String)] = []
        if let contentType = response.contentType { headers.append(("Content-Type", contentType)) }
        headers.append(("Content-Length", String(response.body.count)))
        headers.append(("Connection", "keep-alive"))
        try? await writer.writeHead(status: response.status, reason: response.reason, headers: headers)
        try? await writer.writeBody(response.body)
        await writer.finish(close: incoming.requestsConnectionClose)
    }

    /// A gated call can block for minutes (a person answering a card). An HTTP client aborts a
    /// response that stays byte-silent past its own timeout, so an SSE-capable client gets the head
    /// at once, keepalive comments while the call blocks, then the result as one `data:` event.
    private nonisolated func streamToolCall(
        _ message: JSONValue, binding: Binding, writer: ControlSocketResponseWriter
    ) async {
        writer.closeImmediatelyOnTokenCancellation()
        try? await writer.writeHead(
            status: 200, reason: "OK",
            headers: [
                ("Content-Type", "text/event-stream"), ("Cache-Control", "no-cache"),
                ("Connection", "close"),
            ])
        let keepaliveFrame = Data(": keepalive\n\n".utf8)
        try? await writer.writeBody(keepaliveFrame)
        let components = configuration.sseKeepaliveInterval.components
        let nanoseconds = components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
        let keepalive = writer.scheduleKeepalives(
            every: .nanoseconds(max(1_000_000, nanoseconds)), bytes: keepaliveFrame)
        let reply = await dispatchRPC(message, binding: binding)
        keepalive.cancel()
        var event = Data("data: ".utf8)
        event.append((try? reply.encodedData()) ?? Data())
        event.append(Data("\n\n".utf8))
        try? await writer.writeBody(event)
        await writer.finish(close: true)
    }

    private nonisolated func respond(
        method: String, path: String, body: Data, message: JSONValue?, binding: Binding?
    ) async -> Response {
        guard method == "POST" else { return .methodNotAllowed }
        switch path {
        case Self.preToolUsePath:
            guard let gate = binding?.callbacks.preToolUse else { return .unauthorized }
            // An unreadable body has no path to gate, so it is allowed rather than blocking a tool
            // call over the endpoint's own parse failure.
            guard let message, let toolName = message["tool_name"]?.stringValue else {
                return .json(text: ToolServerWire.preToolUseReply(.allow))
            }
            let decision = await gate(
                PreToolUseCall(
                    toolName: toolName, input: message["tool_input"] ?? .object([:]),
                    toolUseID: message["tool_use_id"]?.stringValue,
                    cwd: message["cwd"]?.stringValue))
            return .json(text: ToolServerWire.preToolUseReply(decision))
        case Self.shellEventPath:
            guard let observed = binding?.callbacks.shellObserved else { return .unauthorized }
            // Fire-and-forget: a report never blocks the shell, and a malformed batch still 202s
            // so it is not retried.
            let events = (message?["events"]?.arrayValue ?? []).map(ShellObservation.init(event:))
            if !events.isEmpty { Task { await observed(events) } }
            return .accepted
        case Self.mcpPath:
            guard let binding, binding.servesMCP else { return .unauthorized }
            guard let message else {
                return .json(ToolServerWire.rpcError(id: .null, code: -32700, message: "Parse error"))
            }
            // Notifications (no id) are acknowledged with no body.
            if message["id"] == nil { return .accepted }
            return .json(await dispatchRPC(message, binding: binding))
        default:
            return binding == nil ? .unauthorized : .notFound
        }
    }

    private nonisolated func dispatchRPC(_ message: JSONValue, binding: Binding) async -> JSONValue {
        let id = message["id"] ?? .null
        let identity = configuration.identity
        switch message["method"]?.stringValue ?? "" {
        case "initialize":
            let requested = message["params"]?["protocolVersion"]?.stringValue ?? "2025-06-18"
            return ToolServerWire.rpcResult(
                id: id,
                result: .object([
                    "protocolVersion": .string(requested),
                    "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                    "serverInfo": .object([
                        "name": .string(identity.implementationName),
                        "version": .string(identity.implementationVersion),
                    ]),
                ]))
        case "ping":
            return ToolServerWire.rpcResult(id: id, result: .object([:]))
        case "tools/list":
            var tools: [JSONValue] = []
            if binding.callbacks.permissionPrompt != nil {
                tools.append(Self.approvalListing(description: identity.approvalToolDescription))
            }
            tools += binding.tools.map(\.listing)
            return ToolServerWire.rpcResult(id: id, result: .object(["tools": .array(tools)]))
        case "tools/call":
            let name = message["params"]?["name"]?.stringValue ?? ""
            let arguments = message["params"]?["arguments"] ?? .object([:])
            if name == Self.approvalToolName {
                guard let prompt = binding.callbacks.permissionPrompt else {
                    return ToolServerWire.toolText(
                        id: id,
                        ToolServerWire.permissionReply(
                            .deny(message: "Approvals are handled natively for this agent.")))
                }
                let call = PermissionPromptCall(
                    toolName: arguments["tool_name"]?.stringValue ?? "unknown",
                    input: arguments["input"] ?? .object([:]),
                    toolUseID: arguments["tool_use_id"]?.stringValue)
                // The bridge: the HTTP response suspends until the plugin's prompt is answered.
                let reply = await prompt(call)
                return ToolServerWire.toolText(id: id, ToolServerWire.permissionReply(reply))
            }
            guard let tool = binding.tools.first(where: { $0.name == name }) else {
                return ToolServerWire.rpcError(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
            return ToolServerWire.toolResult(
                id: id, await callHostTool(tool, arguments: arguments, binding: binding))
        default:
            return ToolServerWire.rpcError(id: id, code: -32601, message: "Method not found")
        }
    }

    /// Run a host tool, behind its approval card when it is gated. A gated tool on a host with no
    /// broker fails closed.
    private nonisolated func callHostTool(
        _ tool: HostTool, arguments: JSONValue, binding: Binding
    ) async -> HostToolResult {
        var arguments = arguments
        if tool.approvalGated {
            guard let brokerFor = configuration.approvals, let policy = configuration.approvalPolicy
            else {
                return .text(Self.denied("This host has no approval broker for gated tools."))
            }
            let context = binding.context
            let resolved = await ToolServerApprovals.decide(
                toolName: configuration.identity.qualifiedName(tool.name), input: arguments,
                toolCallID: nil, session: context.sessionID,
                broker: brokerFor(context.sessionID), policy: policy, risk: tool.risk,
                emit: context.emit, now: configuration.now)
            switch resolved.decision {
            case .allow(let updated): arguments = updated ?? arguments
            case .allowAlways: break
            case .deny(let reason): return .text(Self.denied(reason ?? "Denied by the user."))
            case .cancelRun:
                await context.cancelRun?()
                return .text(Self.denied("The user cancelled the run."))
            }
        }
        return await tool.handler(HostToolCall(arguments: arguments, context: binding.context))
    }

    /// The denial text every gated tool answers with.
    static func denied(_ message: String) -> String {
        JSONValue.object(["denied": .bool(true), "message": .string(message)]).canonicalString()
    }

    static func approvalListing(description: String) -> JSONValue {
        .object([
            "name": .string(approvalToolName),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "tool_name": .object(["type": .string("string")]),
                    "input": .object(["type": .string("object")]),
                    "tool_use_id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("tool_name"), .string("input")]),
            ]),
        ])
    }
}

extension ToolEndpointServer.Response {
    /// A JSON body given as already-encoded text (the hook routes' canonical replies).
    static func json(text: String) -> Self {
        Self(status: 200, reason: "OK", contentType: "application/json", body: Data(text.utf8))
    }
}
