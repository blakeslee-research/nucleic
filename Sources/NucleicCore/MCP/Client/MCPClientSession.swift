import Foundation

public enum MCPClientSessionState: Sendable, Equatable {
    case idle, starting, running
    case failed(String)
    case closed
}

public struct MCPClientRequestTimeouts: Sendable, Equatable {
    public var initializeNanoseconds: UInt64
    public var listToolsNanoseconds: UInt64
    /// Budget for `tools/call`. Deliberately generous — a tool may legitimately run for minutes —
    /// but not unbounded: without it, a server that accepts a call and then never answers parks the
    /// caller's continuation forever, and the pending entry is only released when the whole
    /// transport dies.
    public var callToolNanoseconds: UInt64
    public var otherNanoseconds: UInt64

    public init(
        initializeNanoseconds: UInt64 = 30_000_000_000,
        listToolsNanoseconds: UInt64 = 30_000_000_000,
        callToolNanoseconds: UInt64 = 900_000_000_000,
        otherNanoseconds: UInt64 = 60_000_000_000
    ) {
        self.initializeNanoseconds = initializeNanoseconds
        self.listToolsNanoseconds = listToolsNanoseconds
        self.callToolNanoseconds = callToolNanoseconds
        self.otherNanoseconds = otherNanoseconds
    }

    public static let `default` = MCPClientRequestTimeouts()
}

public actor MCPClientSession {
    public static let supportedProtocolVersions: Set<String> = [
        "2025-06-18", "2025-03-26", "2024-11-05",
    ]

    private struct PendingRequest {
        var continuation: CheckedContinuation<JSONValue, Error>
        var timeoutTask: Task<Void, Never>?
        var sendTask: Task<Void, Never>?
    }

    private let transport: any MCPClientTransport
    /// Captured once, at construction. A single server process may be shared by several sessions
    /// of the same project, and `roots/list` must keep answering with the worktree this process was
    /// actually started for — never with whichever session attached most recently.
    private let scope: MCPBridgeScope
    private let serverName: String
    private let clientVersion: String
    private let timeouts: MCPClientRequestTimeouts
    private let diagnostics = MCPDiagnosticsRing(capacity: 200)
    private var nextID = 1
    private var pending: [MCPJSONRPCID: PendingRequest] = [:]
    private var readTask: Task<Void, Never>?
    private var initializationTask: Task<MCPServerInfo, Error>?
    private var serverInfo: MCPServerInfo?
    private var toolCache: [MCPToolDefinition]?
    private(set) public var state: MCPClientSessionState = .idle

    public init(
        transport: any MCPClientTransport,
        scope: MCPBridgeScope,
        serverName: String = "mcp-server",
        clientVersion: String? = nil,
        timeouts: MCPClientRequestTimeouts = .default
    ) {
        self.transport = transport
        self.scope = scope
        self.serverName = serverName
        self.clientVersion = clientVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "dev"
        self.timeouts = timeouts
    }

    public var pid: Int32? { transport.pid }
    public var cachedToolCount: Int? { toolCache?.count }

    public func initialize() async throws -> MCPServerInfo {
        if let serverInfo { return serverInfo }
        if let initializationTask { return try await initializationTask.value }
        let task = Task { try await self.performInitialize() }
        initializationTask = task
        do {
            let info = try await task.value
            serverInfo = info
            initializationTask = nil
            return info
        } catch {
            initializationTask = nil
            if state != .closed { state = .failed(failureDetail(error)) }
            throw error
        }
    }

    public func listTools() async throws -> [MCPToolDefinition] {
        _ = try await initialize()
        if let toolCache { return toolCache }
        var tools: [MCPToolDefinition] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await request(
                method: "tools/list", params: .object(params),
                timeoutNanoseconds: timeouts.listToolsNanoseconds)
            guard let rawTools = result["tools"]?.arrayValue else {
                throw MCPClientError.protocolViolation("tools/list result is missing tools")
            }
            for rawTool in rawTools {
                do {
                    tools.append(try JSONDecoder().decode(
                        MCPToolDefinition.self, from: rawTool.encodedData()))
                } catch {
                    throw MCPClientError.protocolViolation(
                        "tools/list returned an invalid tool definition: \(error.localizedDescription)")
                }
            }
            cursor = result["nextCursor"]?.stringValue
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw MCPClientError.protocolViolation("tools/list repeated pagination cursor")
            }
        } while cursor != nil
        toolCache = tools
        return tools
    }

    public func callTool(name: String, arguments: JSONValue? = nil) async throws -> JSONValue {
        _ = try await initialize()
        var params: [String: JSONValue] = ["name": .string(name)]
        if let arguments { params["arguments"] = arguments }
        return try await request(
            method: "tools/call", params: .object(params),
            timeoutNanoseconds: timeouts.callToolNanoseconds)
    }

    public func forward(method: String, params: JSONValue? = nil) async throws -> JSONValue {
        guard method.hasPrefix("resources/") || method.hasPrefix("prompts/") else {
            throw MCPClientError.protocolViolation("Only resources/* and prompts/* methods may be forwarded")
        }
        _ = try await initialize()
        return try await request(
            method: method, params: params, timeoutNanoseconds: timeouts.otherNanoseconds)
    }

    public func close() async {
        guard state != .closed else { return }
        state = .closed
        initializationTask?.cancel()
        initializationTask = nil
        readTask?.cancel()
        readTask = nil
        failAllPending(with: MCPClientError.transportClosed(nil))
        await transport.close()
    }

    public func isHealthy() -> Bool {
        if case .running = state { return true }
        return false
    }

    public func failureDescription() -> String? {
        if case .failed(let detail) = state { return detail }
        return nil
    }

    public func diagnosticLines() -> [String] {
        Array((diagnostics.snapshot + transport.diagnosticLines).suffix(200))
    }

    private func performInitialize() async throws -> MCPServerInfo {
        try await startTransportIfNeeded()
        let result = try await request(
            method: "initialize",
            params: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["roots": ["listChanged": false]],
                "clientInfo": ["name": "nucleic", "version": .string(clientVersion)],
            ],
            timeoutNanoseconds: timeouts.initializeNanoseconds)
        guard let version = result["protocolVersion"]?.stringValue else {
            throw MCPClientError.protocolViolation("initialize result is missing protocolVersion")
        }
        guard Self.supportedProtocolVersions.contains(version) else {
            throw MCPClientError.unsupportedProtocolVersion(version)
        }
        let rawServerInfo = result["serverInfo"]
        let info = MCPServerInfo(
            name: rawServerInfo?["name"]?.stringValue ?? serverName,
            version: rawServerInfo?["version"]?.stringValue,
            protocolVersion: version,
            capabilities: result["capabilities"] ?? .object([:]))
        try await transport.send(MCPJSONRPCNotification(method: "notifications/initialized").jsonValue)
        state = .running
        return info
    }

    private func startTransportIfNeeded() async throws {
        switch state {
        case .idle:
            state = .starting
            do {
                try await transport.start()
                let stream = transport.messages
                readTask = Task { [weak self] in
                    for await message in stream {
                        guard !Task.isCancelled else { return }
                        await self?.receive(message)
                    }
                    await self?.transportEnded()
                }
            } catch {
                state = .failed(failureDetail(error))
                throw error
            }
        case .starting, .running:
            return
        case .failed(let detail):
            throw MCPClientError.transportClosed(detail)
        case .closed:
            throw MCPClientError.transportClosed(nil)
        }
    }

    private func request(
        method: String, params: JSONValue?, timeoutNanoseconds: UInt64?
    ) async throws -> JSONValue {
        guard state == .starting || state == .running else {
            throw MCPClientError.transportClosed(failureDescription())
        }
        let id = MCPJSONRPCID.integer(nextID)
        nextID &+= 1
        let message = MCPJSONRPCRequest(id: id, method: method, params: params).jsonValue
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var entry = PendingRequest(continuation: continuation)
                if let timeoutNanoseconds {
                    entry.timeoutTask = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                        await self?.expire(id: id, method: method)
                    }
                }
                pending[id] = entry
                let sendTask = Task<Void, Never> { [weak self] in
                    guard let self else { return }
                    await self.sendRegistered(message, id: id)
                }
                pending[id]?.sendTask = sendTask
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func sendRegistered(_ message: JSONValue, id: MCPJSONRPCID) async {
        do { try await transport.send(message) }
        catch {
            if Task.isCancelled {
                complete(id: id, with: .failure(CancellationError()))
                return
            }
            let detail = failureDetail(error)
            diagnostics.append(detail)
            state = .failed(detail)
            failAllPending(with: MCPClientError.transportClosed(detail))
            await transport.close()
        }
    }

    private func receive(_ raw: JSONValue) async {
        let message: MCPJSONRPCMessage
        do { message = try MCPJSONRPCMessage(jsonValue: raw) }
        catch {
            let detail = failureDetail(error)
            diagnostics.append(detail)
            state = .failed(detail)
            failAllPending(with: error)
            await transport.close()
            return
        }
        switch message {
        case .response(let response):
            if let error = response.error {
                complete(id: response.id, with: .failure(MCPClientError.serverError(
                    code: error.code, message: error.message, data: error.data)))
            } else {
                complete(id: response.id, with: .success(response.result ?? .null))
            }
        case .notification(let notification):
            if notification.method == "notifications/tools/list_changed" {
                toolCache = nil
            } else if notification.method == "notifications/message"
                || notification.method == "notifications/progress" || notification.method == "progress"
            {
                diagnostics.append(notification.jsonValue.canonicalString())
            }
        case .request(let request):
            await handleServerRequest(request)
        }
    }

    private func handleServerRequest(_ request: MCPJSONRPCRequest) async {
        do {
            if request.method == "roots/list" {
                // Answered from this session's own captured scope: see `scope`.
                var roots: [JSONValue] = []
                if let worktree = scope.worktree {
                    let url = URL(fileURLWithPath: worktree)
                    roots.append(["uri": .string(url.absoluteString), "name": .string(url.lastPathComponent)])
                }
                try await transport.send(
                    MCPJSONRPCResponse(id: request.id, result: ["roots": .array(roots)]).jsonValue)
            } else {
                try await transport.send(MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCErrorObject(
                        code: -32601, message: "Client method not supported: \(request.method)"))
                    .jsonValue)
            }
        } catch {
            diagnostics.append("Failed to reply to \(request.method): \(failureDetail(error))")
        }
    }

    private func expire(id: MCPJSONRPCID, method: String) {
        complete(id: id, with: .failure(MCPClientError.timeout(method: method)))
    }

    private func cancel(id: MCPJSONRPCID) {
        complete(id: id, with: .failure(CancellationError()))
    }

    private func complete(id: MCPJSONRPCID, with result: Result<JSONValue, Error>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeoutTask?.cancel()
        entry.sendTask?.cancel()
        entry.continuation.resume(with: result)
    }

    private func transportEnded() {
        guard state != .closed else { return }
        let tail = transport.diagnosticLines.suffix(20).joined(separator: "\n")
        let detail = tail.isEmpty ? "MCP transport closed" : tail
        state = .failed(detail)
        failAllPending(with: MCPClientError.transportClosed(detail))
    }

    private func failAllPending(with error: Error) {
        let entries = Array(pending.values)
        pending.removeAll()
        for entry in entries {
            entry.timeoutTask?.cancel()
            entry.sendTask?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func failureDetail(_ error: Error) -> String {
        (error as? MCPClientError)?.description ?? error.localizedDescription
    }
}
