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
    /// The tokens of the live leases, readable from a listener's event loop without awaiting this
    /// actor: the admission resolver of every listener refuses any other token before a handler is
    /// reserved or a body is read. Updated in step with `bindings` (see `lease`, `revoke`, `stop`).
    private nonisolated let liveTokens = LiveTokens()
    private var loopback: ControlSocketServer?
    private var loopbackPort: UInt16?
    private var loopbackStart: Task<UInt16, Error>?
    private var unixListeners: [String: ControlSocketServer] = [:]
    /// Leases holding each binder-bound socket.
    private var socketHolders: [String: Set<String>] = [:]
    /// Binder-bound sockets their owner retained (``retainSocket(_:forToken:)``): they stay listening
    /// while no lease holds them, with the session that bound each. A workspace bind-mounts the
    /// socket file into its container by inode, and the container outlives a turn, so the listener
    /// (and with it the file) must too. It ends when the container does
    /// (``releaseRetainedSocket(_:)``), with the owning session (`endSession`), or with the server.
    /// With no lease held a retained socket serves no token, so every request on it is refused
    /// exactly as an unknown token is.
    private var retainedSockets: [String: SessionID] = [:]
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
            retainedSockets.removeValue(forKey: path)
            throw ToolServerError.listenerDidNotBind(String(describing: error))
        }
    }

    /// Stop the Unix listener at `path` and unlink its file.
    public func stopListening(unixSocketPath path: String) {
        unixListeners.removeValue(forKey: path)?.stop()
        socketHolders.removeValue(forKey: path)
        retainedSockets.removeValue(forKey: path)
    }

    /// The container a binder-bound socket was relayed into has stopped, so the socket no longer
    /// has to outlive a turn: stop it now when no lease holds it, else when the last holder
    /// releases. A path that was never retained is left alone.
    package func releaseRetainedSocket(_ path: String) {
        guard retainedSockets.removeValue(forKey: path) != nil else { return }
        if socketHolders[path]?.isEmpty ?? true { stopListening(unixSocketPath: path) }
    }

    public func isListening(unixSocketPath path: String) -> Bool {
        unixListeners[path]?.isUnixListening(at: path) == true
    }

    /// The Unix listener's connection and handler counters (active and peak), for tests that watch
    /// whether a request reached a handler slot.
    package func listenerStats(unixSocketPath path: String) -> ControlSocketTelemetrySnapshot? {
        unixListeners[path]?.telemetry.snapshot()
    }

    /// Stop every listener and revoke every lease. Blocked calls see their connection close.
    public func stop() {
        stopped = true
        liveTokens.removeAll()
        for token in bindings.keys { cancelEverywhere(token: token) }
        bindings.removeAll()
        loopback?.stop()
        loopback = nil
        loopbackPort = nil
        for listener in unixListeners.values { listener.stop() }
        unixListeners.removeAll()
        socketHolders.removeAll()
        retainedSockets.removeAll()
    }

    // MARK: Binder support

    /// Bind `token`'s run to a Unix socket a workspace relays into its guest. The socket stays up
    /// while any lease that bound it is live, and closes when the last one releases unless its
    /// owner retained it (``retainSocket(_:forToken:)``).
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

    /// Keep `path`, which `token`'s lease bound, listening after the last lease releases it: the
    /// container it is relayed into outlives a turn and mounts the socket file by inode. Only a
    /// caller that will also give the socket back (``releaseRetainedSocket(_:)``, when that
    /// container stops) retains one; every other bound socket closes with its last lease. Returns
    /// whether the socket is retained now (it is not when the lease is gone or the socket is not
    /// the one this server is listening on).
    @discardableResult
    package func retainSocket(_ path: String, forToken token: String) -> Bool {
        guard let binding = bindings[token], binding.boundSockets.contains(path),
            unixListeners[path]?.isUnixListening(at: path) == true
        else { return false }
        retainedSockets[path] = binding.context.sessionID
        return true
    }

    /// Note the relayed control socket's host path for `token`'s run.
    func noteHostShellSocket(token: String, path: String?) {
        bindings[token]?.hostShellSocketPath = path
    }

    /// `token` no longer holds `path`. The last holder leaving stops a listener nothing retained
    /// (a bind that lost its lease while it bound); a retained one keeps listening with no holder.
    private func releaseSocket(_ path: String, from token: String) {
        socketHolders[path]?.remove(token)
        guard socketHolders[path]?.isEmpty ?? true else { return }
        if retainedSockets[path] == nil {
            stopListening(unixSocketPath: path)
        } else {
            socketHolders.removeValue(forKey: path)
            // The listener (and its file) stays for the container's next turn, but nothing that
            // connected under the finished turn may linger into the idle period: close what is
            // open, not the listening socket.
            unixListeners[path]?.closeConnections()
        }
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
        // Admitted from here on, and before the caller can hand the token to anyone.
        liveTokens.insert(token)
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
        // The session is over: its retained sockets go with it (the container may idle on, but no
        // later turn of this session will bind its file again).
        for (path, owner) in retainedSockets where owner == session {
            releaseRetainedSocket(path)
        }
    }

    private func revoke(token: String) {
        // Refused at the door from this line on, before anything else is torn down.
        liveTokens.remove(token)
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
        let live = liveTokens
        return ControlSocketServer(
            policy: .approval, label: "tool-server",
            handler: { [weak self] request, writer in
                guard let self else {
                    await writer.finish(close: true)
                    return
                }
                await self.serve(request, writer: writer)
            },
            // A request whose bearer token names no live lease is refused before a handler is
            // reserved (the handler budget is process-wide) and before any body is read, so a
            // process in a long-lived container cannot hold slots with made-up tokens. The status
            // is the one `respond` gives such a request: 405 for a method other than POST, else 401.
            admissionResolver: { method, _, headers in
                let authorization = headers["authorization"] ?? ""
                let token =
                    authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
                if live.contains(token) { return .key(token) }
                return .refuse(
                    status: method == "POST" ? 401 : 405, reason: .unauthenticated,
                    detail: token.isEmpty ? "absent" : "unknown")
            })
    }

    /// What a listener's event loop sees of the live leases.
    private final class LiveTokens: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: Set<String> = []

        func insert(_ token: String) { lock.withLock { _ = tokens.insert(token) } }
        func remove(_ token: String) { lock.withLock { _ = tokens.remove(token) } }
        func removeAll() { lock.withLock { tokens.removeAll() } }
        func contains(_ token: String) -> Bool { lock.withLock { tokens.contains(token) } }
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
            await streamToolCall(
                message, binding: binding, writer: writer, close: incoming.requestsConnectionClose)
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
    ///
    /// The stream has no length, so it is framed by chunked transfer encoding (the transport adds it
    /// to a response head with no `Content-Length`) and ends with the terminating chunk; the
    /// connection then serves the client's next request unless the client asked to close. A token
    /// cancelled mid-stream still closes the connection at once.
    private nonisolated func streamToolCall(
        _ message: JSONValue, binding: Binding, writer: ControlSocketResponseWriter, close: Bool
    ) async {
        writer.closeImmediatelyOnTokenCancellation()
        try? await writer.writeHead(
            status: 200, reason: "OK",
            headers: [
                ("Content-Type", "text/event-stream"), ("Cache-Control", "no-cache"),
                ("Connection", close ? "close" : "keep-alive"),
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
        await writer.finish(close: close)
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
                let reply = await MCPServerCore.permissionReply(
                    arguments: arguments, handler: binding.callbacks.permissionPrompt)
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
        MCPServerCore.approvalListing(description: description)
    }
}

extension ToolEndpointServer.Response {
    /// A JSON body given as already-encoded text (the hook routes' canonical replies).
    static func json(text: String) -> Self {
        Self(status: 200, reason: "OK", contentType: "application/json", body: Data(text.utf8))
    }
}

extension ToolEndpointServer {
    /// Owner-side P11 tunnel acceptance, using exactly the token's ordinary dispatch path.
    public func acceptRunLease(_ lease: ToolEndpointLease, path: String, body: Data)
        async -> RunLeaseHTTPReply {
        let binding = binding(forToken: lease.token)
        let reply = await respond(method: "POST", path: path, body: body,
                                  message: try? ProtocolJSON.decode(JSONValue.self, from: body),
                                  binding: binding)
        return RunLeaseHTTPReply(status: reply.status, contentType: reply.contentType, body: reply.body)
    }
}
