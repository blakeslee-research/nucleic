import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// Whole HTTP bodies travel inside the acknowledged lease stream, with the token scoped at each
/// end. No listener on the grantor can choose a different owner endpoint or session.
public struct RunLeaseHTTPReply: Sendable, Codable {
    public let status: Int
    public let contentType: String?
    public let body: Data
    public init(status: Int, contentType: String? = nil, body: Data = Data()) {
        self.status = status; self.contentType = contentType; self.body = body
    }
}

/// Owner authority. The request (including host extensions and tool grants) is supplied locally;
/// nothing the grantor sends can increase it or select another session or bearer token.
public actor RunLeaseToolOwner {
    public typealias Accept = @Sendable (ToolEndpointLease, String, Data) async throws -> RunLeaseHTTPReply
    private let endpoint: any HydrangeaToolEndpointPort
    private let request: ToolEndpointRequest
    private let broker: any HydrangeaApprovalBroker
    private let accept: Accept
    private var lease: ToolEndpointLease?
    private var opening = false
    private var closed = false
    private var cards: Set<ApprovalID> = []
    private var emissionTask: Task<Void, Never>?
    private var emissions: AsyncStream<AgentEvent>.Continuation?
    public init(endpoint: any HydrangeaToolEndpointPort, request: ToolEndpointRequest,
                broker: any HydrangeaApprovalBroker, accept: @escaping Accept) {
        self.endpoint = endpoint; self.request = request; self.broker = broker; self.accept = accept
    }
    public func handle(peer: RunLeasePeer, method: String, value: JSONValue) async throws -> JSONValue {
        guard !closed else { throw LeaseStreamError.closed }
        switch method {
        case "endpoint.lease":
            guard lease == nil, !opening else { throw LeaseStreamError.busy }
            opening = true
            defer { opening = false }
            let (events, emit) = AsyncStream<AgentEvent>.makeStream()
            emissions = emit
            emissionTask = Task {
                for await event in events {
                    _ = try? await peer.call("callback.emit", RunLeaseCoding.encode(event))
                }
            }
            let callbacks = ToolEndpointCallbacks(
                permissionPrompt: { call in
                    do {
                        let result = try await peer.call("callback.permission", .object([
                            "tool": .string(call.toolName), "input": call.input,
                            "id": call.toolUseID.map(JSONValue.string) ?? .null]))
                        if let reason = result["deny"]?.stringValue { return .deny(message: reason) }
                        return .allow(updatedInput: result["input"] ?? call.input)
                    } catch { return .deny(message: "Run lease lost") }
                },
                preToolUse: { call in
                    do {
                        let result = try await peer.call("callback.preToolUse", .object([
                            "tool": .string(call.toolName), "input": call.input,
                            "id": call.toolUseID.map(JSONValue.string) ?? .null,
                            "cwd": call.cwd.map(JSONValue.string) ?? .null]))
                        if let reason = result["deny"]?.stringValue { return .deny(reason: reason) }
                        return .allow
                    } catch { return .deny(reason: "Run lease lost") }
                },
                shellObserved: { events in
                    _ = try? await peer.call("callback.shell", .array(events.map(\.event)))
                },
                emit: { kind, native in
                    // The backend owns provisional sequencing; the owner remains the writer.
                    let event = AgentEvent(sessionID: self.request.sessionID, seq: 0, at: Date(),
                                          backend: self.request.backend, nativeType: native, kind: kind)
                    emit.yield(event)
                },
                cancelRun: { _ = try? await peer.call("callback.cancel") })
            let result = try await endpoint.lease(request, callbacks: callbacks)
            guard !closed else { await endpoint.release(result); throw LeaseStreamError.closed }
            lease = result
            return ToolEndpointLeaseCoding.encode(result)
        case "endpoint.http":
            guard let lease, let path = value["path"]?.stringValue,
                  path.hasPrefix("/"), !path.hasPrefix("//"),
                  let data = value["body"]?.stringValue.flatMap({ Data(base64Encoded: $0) })
            else { throw LeaseStreamError.invalidFrame }
            return try RunLeaseCoding.encode(await accept(lease, path, data))
        case "endpoint.release": await close(); return .null
        case "approval":
            let card = try RunLeaseCoding.decode(ApprovalRequest.self, value)
            guard card.sessionID == request.sessionID else { throw LeaseStreamError.invalidFrame }
            cards.insert(card.id)
            defer { cards.remove(card.id) }
            return try RunLeaseCoding.encode(await broker.waitForDecision(card))
        default: throw LeaseStreamError.invalidFrame
        }
    }
    public func close() async {
        closed = true
        emissions?.finish(); emissions = nil
        emissionTask?.cancel(); emissionTask = nil
        for id in cards { _ = await broker.resolve(id, .deny(reason: "Run lease ended"), by: "system") }
        cards.removeAll()
        if let lease { self.lease = nil; await endpoint.release(lease) }
    }
}

/// Grantor-side HTTP server. Every tool and hook request is executed by the owner's endpoint.
/// The grantor only terminates the guest's local socket and translates its scoped bearer token.
public actor RunLeaseToolEndpoint: HydrangeaToolEndpointPort, ToolEndpointServerHandle {
    private let peer: RunLeasePeer
    private let unixSocket: String?
    private let guestPort: UInt16?
    private var server: ControlSocketServer?
    private var current: ToolEndpointLease?
    private var callbacks = ToolEndpointCallbacks()
    public init(peer: RunLeasePeer, unixSocket: String? = nil, guestPort: UInt16? = nil) {
        self.peer = peer; self.unixSocket = unixSocket; self.guestPort = guestPort
    }
    public func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease {
        guard current == nil else { throw LeaseStreamError.busy }
        self.callbacks = callbacks
        await peer.onClose { [weak self] in await self?.closeLocal() }
        await peer.install { [weak self] method, value in
            guard let self else { throw LeaseStreamError.closed }
            return try await self.callback(method, value)
        }
        let owner = try ToolEndpointLeaseCoding.decode(await peer.call("endpoint.lease"))
        let token = UUID().uuidString
        let listener = ControlSocketServer(policy: .approval) { [weak self] incoming, writer in
            do {
                guard let self, incoming.method == "POST", incoming.bearerToken == token else {
                    try await writer.writeHead(status: 401, reason: "Unauthorized", headers: [])
                    await writer.finish(close: true); return
                }
                let body = try await incoming.body.collect()
                let reply = try await self.forward(path: incoming.path, body: body)
                try await writer.writeHead(status: reply.status, reason: "Response",
                    headers: [("Content-Type", reply.contentType ?? "application/json")])
                try await writer.writeBody(reply.body)
                await writer.finish(close: true)
            } catch { await writer.finish(close: true) }
        }
        let port: UInt16
        if let unixSocket, let guestPort {
            _ = try await listener.startUnix(path: unixSocket)
            port = guestPort
        } else { port = try await listener.startTCP(host: "127.0.0.1") }
        server = listener
        let address = "http://127.0.0.1:\(port)"
        let oldAddress = owner.url.hasSuffix("/mcp") ? String(owner.url.dropLast(4)) : owner.url
        // Rebase only owner-local endpoints. Stdio launch documents and external server URLs stay.
        func rebase(_ value: String) -> String {
            value.replacingOccurrences(of: oldAddress, with: address)
                .replacingOccurrences(of: owner.token, with: token)
        }
        let lease = ToolEndpointLease(token: token, url: rebase(owner.url),
            mcpConfigJSON: rebase(owner.mcpConfigJSON), tools: owner.tools,
            hookEnv: owner.hookEnv.mapValues(rebase), serverName: owner.serverName,
            tokenEnvVar: owner.tokenEnvVar,
            servers: owner.servers.map { server in
                switch server.transport {
                case .http(let url, let env):
                    return AdvertisedServer(name: server.name, transport: .http(url: rebase(url), bearerEnv: env),
                                            autoApprove: server.autoApprove, workspace: server.workspace)
                case .stdio: return server
                }
            }, skipped: owner.skipped, unattended: owner.unattended, blockedNatives: owner.blockedNatives)
        current = lease
        return lease
    }
    public func isListening() -> Bool {
        guard let server, current != nil else { return false }
        if let unixSocket { return server.isUnixListening(at: unixSocket) }
        return server.isTCPListening
    }
    public func forward(path: String, body: Data) async throws -> RunLeaseHTTPReply {
        try RunLeaseCoding.decode(RunLeaseHTTPReply.self, await peer.call("endpoint.http", .object([
            "path": .string(path), "body": .string(body.base64EncodedString())])))
    }
    private func callback(_ method: String, _ value: JSONValue) async throws -> JSONValue {
        switch method {
        case "callback.permission":
            guard let handler = callbacks.permissionPrompt else { return .object(["deny": .string("No permission gate")]) }
            let reply = await handler(.init(toolName: value["tool"]?.stringValue ?? "", input: value["input"] ?? .null,
                                            toolUseID: value["id"]?.stringValue))
            switch reply {
            case .allow(let input): return .object(["input": input])
            case .deny(let reason): return .object(["deny": .string(reason)])
            }
        case "callback.preToolUse":
            guard let handler = callbacks.preToolUse else { return .object(["deny": .string("No edit gate")]) }
            let reply = await handler(.init(toolName: value["tool"]?.stringValue ?? "", input: value["input"] ?? .null,
                                            toolUseID: value["id"]?.stringValue, cwd: value["cwd"]?.stringValue))
            if case .deny(let reason) = reply { return .object(["deny": .string(reason)]) }
            return .null
        case "callback.shell":
            await callbacks.shellObserved?((value.arrayValue ?? []).map(ShellObservation.init(event:)))
        case "callback.emit":
            let event = try RunLeaseCoding.decode(AgentEvent.self, value)
            callbacks.emit?(event.kind, event.nativeType)
        case "callback.cancel": await callbacks.cancelRun?()
        default: throw LeaseStreamError.invalidFrame
        }
        return .null
    }
    public func release(_ lease: ToolEndpointLease) async {
        guard current?.token == lease.token else { return }
        closeLocal()
        _ = try? await peer.call("endpoint.release")
    }
    private func closeLocal() {
        current = nil
        server?.stop(); server = nil
    }
    public func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {}
    public func leasedServer(_ lease: ToolEndpointLease) async -> (any ToolEndpointServerHandle)? { self }
}
