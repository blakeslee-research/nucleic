import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Attaches the pure Anthropic/OpenAI/xAI translation engine to ClaudeTokenProxy's upstream seam.
/// Every entry point takes the host's ``TranslationTarget/Resolver`` (its override keys are host
/// data); the host declares its own overloads that pass it.
public enum TranslatingUpstream {
    public typealias CredentialResolver = @Sendable (TranslationTarget.Provider) async -> [String]
    public typealias ProviderUpstream = @Sendable (
        _ baseURL: URL, _ request: ClaudeTokenProxy.UpstreamRequest
    ) async throws -> ClaudeTokenProxy.UpstreamResponse
    public typealias ActiveTranslationTargets = @Sendable () async -> Set<TranslationTarget>

    private static let pingIntervalNanos: UInt64 = 20 * 1_000_000_000

    /// A host translating upstream whose provider credentials come from a host's credential port
    /// (its Grok access token and stored OpenAI/xAI keys). The host-side `make(target:)` is this over
    /// the host's own port.
    public static func make(
        target: TranslationTarget, credentialPort: any HydrangeaCredentialPort,
        resolveTarget: @escaping TranslationTarget.Resolver
    ) -> ClaudeTokenProxy.Upstream {
        let sources = TranslationCredentials.Sources.port(credentialPort)
        return make(
            target: target,
            credentials: { await TranslationCredentials.resolve(provider: $0, sources: sources) },
            upstream: liveProviderUpstream, resolveTarget: resolveTarget)
    }

    /// Injectable form used by integration tests and alternate credential stores.
    public static func make(
        target: TranslationTarget,
        credentials: @escaping CredentialResolver,
        upstream: @escaping ProviderUpstream,
        resolveTarget: @escaping TranslationTarget.Resolver
    ) -> ClaudeTokenProxy.Upstream {
        { incoming in
            do {
                let request = try await buffered(incoming)
                let requestModel = (try? AnthropicMessagesRequest(data: request.body))?.model
                let effectiveTarget = resolveTarget(requestModel).flatMap {
                    $0.provider == target.provider ? $0 : nil
                } ?? target
                return try await route(
                    request, target: effectiveTarget, credentials: credentials, upstream: upstream)
            } catch {
                return errorResponse(status: 400, message: String(describing: error))
            }
        }
    }

    /// One physical proxy can serve a shared container's Anthropic, OpenAI, and xAI sessions.
    /// With no translated leases this is a true pass-through: the request body remains streaming
    /// and even startup probes reach Anthropic exactly as they did before translation existed.
    /// Once a translated lease is active, dispatch is deliberately strict: only a foreign model
    /// associated with an actively leased provider and explicit `claude-*` models may proceed.
    /// Mixed containers therefore buffer Claude requests (32 MiB cap); that is the accepted cost of
    /// opting into mixed routing, while pure-Anthropic containers retain the original upload path.
    public static func makeDispatching(
        activeTranslationTargets: @escaping ActiveTranslationTargets,
        credentials: @escaping CredentialResolver,
        upstream: @escaping ProviderUpstream = liveProviderUpstream,
        anthropicUpstream: @escaping ClaudeTokenProxy.Upstream = ClaudeTokenProxy.liveUpstream,
        resolveTarget: @escaping TranslationTarget.Resolver
    ) -> ClaudeTokenProxy.Upstream {
        { incoming in
            let activeTargets = await activeTranslationTargets()
            guard !activeTargets.isEmpty else {
                return try await anthropicUpstream(incoming)
            }

            let path = requestPath(incoming.path)
            if incoming.method.uppercased() == "HEAD", path == "/api/hello" {
                return emptyResponse()
            }
            if incoming.method.uppercased() == "GET", path == "/v1/models" {
                return jsonResponse(status: 200, body: Data(#"{"data":[]}"#.utf8))
            }

            let request: ClaudeTokenProxy.UpstreamRequest
            do {
                request = try await buffered(incoming)
            } catch {
                return dispatchError(
                    status: 400, model: "<unparseable>", detail: String(describing: error))
            }
            let parsed: AnthropicMessagesRequest
            do {
                parsed = try AnthropicMessagesRequest(data: request.body)
            } catch {
                return dispatchError(
                    status: 400, model: "<unparseable>", detail: String(describing: error))
            }
            guard let model = parsed.model, !model.isEmpty else {
                return dispatchError(status: 400, model: "<missing>", detail: "model is required")
            }
            let catalogTarget = resolveTarget(model.lowercased())
            if let activeTarget = activeTargets.first(where: { activeTarget in
                let leasedModelIDs = [
                    activeTarget.requestedSKU,
                    activeTarget.upstreamModelID,
                    activeTarget.backgroundModelID,
                ]
                let matchesLeasedModelID = leasedModelIDs.contains {
                    $0.caseInsensitiveCompare(model) == .orderedSame
                }
                guard let catalogTarget else { return matchesLeasedModelID }
                return catalogTarget.provider == activeTarget.provider
            }) {
                let effectiveTarget = catalogTarget ?? activeTarget
                return try await route(
                    request, target: effectiveTarget, credentials: credentials, upstream: upstream)
            }
            if model.lowercased().hasPrefix("claude-") {
                // Deliberate policy: containers may mix Claude and translated sessions, so an
                // explicit Claude model keeps access to the OAuth-bearing Anthropic lane.
                return try await anthropicUpstream(request)
            }
            let detail = catalogTarget == nil
                ? "model is not a recognized Claude, GPT, or Grok SKU"
                : "model has no active translated lease in this container"
            return dispatchError(status: 404, model: model, detail: detail)
        }
    }

    private static func route(
        _ request: ClaudeTokenProxy.UpstreamRequest,
        target: TranslationTarget,
        credentials: @escaping CredentialResolver,
        upstream: @escaping ProviderUpstream
    ) async throws -> ClaudeTokenProxy.UpstreamResponse {
        let method = request.method.uppercased()
        let path = requestPath(request.path)
        if method == "HEAD", path == "/api/hello" { return emptyResponse() }
        if method == "GET", path == "/v1/models" {
            return jsonResponse(status: 200, body: Data(#"{"data":[]}"#.utf8))
        }
        if method == "POST", path == "/v1/messages/count_tokens" {
            do {
                return jsonResponse(
                    status: 200, body: try TranslationTokenEstimator.response(for: request.body))
            } catch {
                return errorResponse(status: 400, message: String(describing: error))
            }
        }
        guard method == "POST", path == "/v1/messages" else {
            return errorResponse(status: 404, message: "Translation proxy route not found")
        }
        let anthropicRequest: AnthropicMessagesRequest
        do {
            anthropicRequest = try AnthropicMessagesRequest(data: request.body)
        } catch {
            return errorResponse(status: 400, message: String(describing: error))
        }
        let wantsStream = anthropicRequest.stream

        let resolved = await credentials(target.provider)
        guard !resolved.isEmpty else {
            let provider = target.provider == .openAI ? "OpenAI" : "xAI"
            let extra = target.provider == .xAI ? " or sign in to Grok" : ""
            return errorResponse(
                status: 401,
                message: "No \(provider) credential is available. Add a \(provider) API key in Settings ▸ Control\(extra), then try again.")
        }

        let translatedBody: Data
        let upstreamPath: String
        do {
            switch target.provider {
            case .openAI:
                translatedBody = try OpenAIResponsesTranslator.translate(
                    request: request.body, target: target)
                upstreamPath = "/v1/responses"
            case .xAI:
                translatedBody = try XAIMessagesShim.rewriteRequest(request.body, target: target)
                upstreamPath = "/v1/messages"
            }
        } catch {
            return errorResponse(status: 400, message: String(describing: error))
        }

        let attempts = Array(resolved.prefix(2))
        for (index, credential) in attempts.enumerated() {
            let outbound = ClaudeTokenProxy.UpstreamRequest(
                method: "POST",
                path: upstreamPath,
                headers: upstreamHeaders(
                    from: request.headers, credential: credential, stream: wantsStream),
                body: translatedBody)
            let response: ClaudeTokenProxy.UpstreamResponse
            do {
                response = try await upstream(target.baseURL, outbound)
            } catch {
                return errorResponse(
                    status: 502, message: "\(providerName(target.provider)) request failed: \(error)")
            }
            if response.status == 401, index == 0, attempts.count > 1 {
                response.cancelBody()
                continue
            }
            guard (200..<300).contains(response.status) else {
                let body = try? await collect(response.body)
                let normalized = target.provider == .xAI
                    ? XAIMessagesShim.normalizeError(
                        status: response.status, body: body, headers: response.headers)
                    : TranslationErrors.response(
                        status: response.status, upstreamBody: body,
                        upstreamHeaders: response.headers)
                return jsonResponse(
                    status: normalized.status, body: normalized.body, headers: normalized.headers)
            }
            if wantsStream { return translatedStreamResponse(response, target: target) }
            return await translatedNonStreamingResponse(response, target: target)
        }
        return errorResponse(status: 401, message: "Upstream authentication failed")
    }

    private static func translatedStreamResponse(
        _ response: ClaudeTokenProxy.UpstreamResponse,
        target: TranslationTarget
    ) -> ClaudeTokenProxy.UpstreamResponse {
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let emitter = TranslationStreamEmitter(
                target: target, continuation: continuation)
            let producer = Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            for try await chunk in response.body {
                                try await emitter.feed(chunk)
                            }
                            try await emitter.finish()
                        } catch is CancellationError {
                            await emitter.cancel()
                        } catch {
                            await emitter.fail(error)
                        }
                    }
                    group.addTask {
                        while !Task.isCancelled {
                            do {
                                try await Task.sleep(nanoseconds: pingIntervalNanos)
                            } catch { return }
                            await emitter.pingIfSilent()
                        }
                    }
                    _ = await group.next()
                    group.cancelAll()
                }
            }
            continuation.onTermination = { _ in
                producer.cancel()
                response.cancelBody()
            }
        }
        return ClaudeTokenProxy.UpstreamResponse(
            status: 200,
            headers: [
                (name: "content-type", value: "text/event-stream"),
                (name: "cache-control", value: "no-cache"),
            ],
            body: body)
    }

    private static func translatedNonStreamingResponse(
        _ response: ClaudeTokenProxy.UpstreamResponse,
        target: TranslationTarget
    ) async -> ClaudeTokenProxy.UpstreamResponse {
        do {
            let upstreamBody = try await collect(response.body)
            switch target.provider {
            case .openAI:
                let value = try JSONValue(parsing: upstreamBody)
                var bridge = OpenAIResponsesSSEBridge(model: target.upstreamModelID)
                let completed = AnthropicSSE.frame(event: "response.completed", value: [
                    "type": "response.completed", "response": value,
                ])
                var frames = try bridge.feed(completed)
                frames += try bridge.finish()
                var accumulator = AnthropicMessageAccumulator()
                for frame in frames { try accumulator.feed(frame) }
                let normalized = try accumulator.finish()
                return jsonResponse(
                    status: normalized.status, body: normalized.body,
                    headers: normalized.headers)
            case .xAI:
                let normalized = try XAIMessagesShim.normalizeNonStreamingResponse(
                    upstreamBody, target: target)
                return jsonResponse(status: 200, body: normalized)
            }
        } catch {
            return errorResponse(
                status: 502,
                message: "\(providerName(target.provider)) returned an invalid non-streaming response: \(error)")
        }
    }

    private static func buffered(
        _ request: ClaudeTokenProxy.UpstreamRequest
    ) async throws -> ClaudeTokenProxy.UpstreamRequest {
        let body = try await request.collectBody()
        return ClaudeTokenProxy.UpstreamRequest(
            method: request.method, path: request.path, headers: request.headers, body: body)
    }

    private static func upstreamHeaders(
        from incoming: [(name: String, value: String)], credential: String, stream: Bool
    ) -> [(name: String, value: String)] {
        var headers = incoming.filter { header in
            let name = header.name.lowercased()
            return name != "authorization" && name != "x-api-key"
                && name != "host" && name != "content-length"
                && !name.hasPrefix("anthropic-")
        }
        headers.removeAll {
            $0.name.caseInsensitiveCompare("content-type") == .orderedSame
                || $0.name.caseInsensitiveCompare("accept") == .orderedSame
        }
        headers.append((name: "content-type", value: "application/json"))
        headers.append((name: "accept", value: stream ? "text/event-stream" : "application/json"))
        headers.append((name: "authorization", value: "Bearer \(credential)"))
        return headers
    }

    private static func collect(
        _ stream: AsyncThrowingStream<Data, Error>, maximumBytes: Int = 4 * 1024 * 1024
    ) async throws -> Data {
        var body = Data()
        for try await chunk in stream {
            guard body.count <= maximumBytes - chunk.count else {
                throw ClaudeTokenProxy.ProxyError.upstreamBufferOverflow
            }
            body.append(chunk)
        }
        return body
    }

    private static func requestPath(_ pathAndQuery: String) -> String {
        pathAndQuery.split(separator: "?", maxSplits: 1).first.map(String.init) ?? pathAndQuery
    }

    private static func providerName(_ provider: TranslationTarget.Provider) -> String {
        provider == .openAI ? "OpenAI" : "xAI"
    }

    private static func emptyResponse() -> ClaudeTokenProxy.UpstreamResponse {
        ClaudeTokenProxy.UpstreamResponse(status: 200, headers: [], body: finishedStream())
    }

    private static func jsonResponse(
        status: Int,
        body: Data,
        headers: [(name: String, value: String)] = [
            (name: "content-type", value: "application/json")
        ]
    ) -> ClaudeTokenProxy.UpstreamResponse {
        ClaudeTokenProxy.UpstreamResponse(
            status: status, headers: headers, body: finishedStream(body))
    }

    private static func errorResponse(
        status: Int, message: String
    ) -> ClaudeTokenProxy.UpstreamResponse {
        jsonResponse(
            status: status,
            body: (try? TranslationErrors.envelope(
                status: status, message: message).encodedData()) ?? Data())
    }

    private static func dispatchError(
        status: Int, model: String, detail: String
    ) -> ClaudeTokenProxy.UpstreamResponse {
        errorResponse(status: status, message: "Cannot dispatch model '\(model)': \(detail)")
    }

    private static func finishedStream(
        _ data: Data? = nil
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            if let data, !data.isEmpty { continuation.yield(data) }
            continuation.finish()
        }
    }

    /// The live provider round trip (URLSession to the target's base URL); public because the host's
    /// overloads and the dispatcher's signature default to it.
    public static let liveProviderUpstream: ProviderUpstream = { baseURL, request in
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return try await ClaudeTokenProxy.makeLiveUpstream(base: base)(request)
    }
}

/// Reassembles the bridge's canonical Anthropic SSE lifecycle into one non-streaming Message.
/// Keeping this downstream of the bridge gives streaming and JSON callers identical block, stop,
/// and usage semantics instead of maintaining a second OpenAI response translator.
private struct AnthropicMessageAccumulator {
    private var parser = IncrementalSSEParser()
    private var message: [String: JSONValue]?
    private var blocks: [Int: [String: JSONValue]] = [:]
    private var toolArgumentFragments: [Int: String] = [:]
    private var sawMessageStop = false
    private var terminalError: JSONValue?

    mutating func feed(_ bytes: Data) throws {
        for frame in parser.feed(bytes) { try consume(frame) }
    }

    mutating func finish() throws -> TranslationErrorResponse {
        for frame in parser.finish() { try consume(frame) }
        if let terminalError {
            let type = terminalError["error"]?["type"]?.stringValue
            return TranslationErrorResponse(
                status: TranslationErrors.status(forAnthropicErrorType: type),
                headers: [(name: "content-type", value: "application/json")],
                body: try terminalError.encodedData())
        }
        guard var message, sawMessageStop else {
            throw TranslationEngineError.invalidUpstreamEvent(
                "translated response did not complete an Anthropic message")
        }
        message["content"] = .array(blocks.keys.sorted().compactMap { index in
            blocks[index].map(JSONValue.object)
        })
        return TranslationErrorResponse(
            status: 200,
            headers: [(name: "content-type", value: "application/json")],
            body: try JSONValue.object(message).encodedData())
    }

    private mutating func consume(_ frame: SSEFrame) throws {
        guard !frame.isComment, !frame.data.isEmpty,
            let value = try? JSONValue(parsing: frame.data),
            let type = value["type"]?.stringValue ?? frame.event
        else { return }
        switch type {
        case "message_start":
            guard let started = value["message"]?.objectValue else {
                throw TranslationEngineError.invalidUpstreamEvent(
                    "message_start did not contain a message")
            }
            message = started
        case "content_block_start":
            guard let index = value["index"]?.intValue,
                let block = value["content_block"]?.objectValue
            else {
                throw TranslationEngineError.invalidUpstreamEvent(
                    "content_block_start was malformed")
            }
            blocks[index] = block
        case "content_block_delta":
            guard let index = value["index"]?.intValue, var block = blocks[index],
                let delta = value["delta"]
            else {
                throw TranslationEngineError.invalidUpstreamEvent(
                    "content_block_delta targeted an unopened block")
            }
            switch delta["type"]?.stringValue {
            case "text_delta":
                block["text"] = .string(
                    (block["text"]?.stringValue ?? "") + (delta["text"]?.stringValue ?? ""))
            case "thinking_delta":
                block["thinking"] = .string(
                    (block["thinking"]?.stringValue ?? "")
                        + (delta["thinking"]?.stringValue ?? ""))
            case "signature_delta":
                block["signature"] = .string(
                    (block["signature"]?.stringValue ?? "")
                        + (delta["signature"]?.stringValue ?? ""))
            case "input_json_delta":
                toolArgumentFragments[index, default: ""] +=
                    delta["partial_json"]?.stringValue ?? ""
            default:
                break
            }
            blocks[index] = block
        case "content_block_stop":
            guard let index = value["index"]?.intValue, var block = blocks[index] else {
                throw TranslationEngineError.invalidUpstreamEvent(
                    "content_block_stop targeted an unopened block")
            }
            if let fragments = toolArgumentFragments.removeValue(forKey: index),
                !fragments.isEmpty
            {
                block["input"] = try JSONValue(parsing: fragments)
                blocks[index] = block
            }
        case "message_delta":
            guard var current = message else {
                throw TranslationEngineError.invalidUpstreamEvent(
                    "message_delta arrived before message_start")
            }
            if let delta = value["delta"]?.objectValue {
                for (key, field) in delta { current[key] = field }
            }
            if let deltaUsage = value["usage"]?.objectValue {
                var usage = current["usage"]?.objectValue ?? [:]
                for (key, field) in deltaUsage { usage[key] = field }
                current["usage"] = .object(usage)
            }
            message = current
        case "message_stop":
            sawMessageStop = true
        case "error":
            terminalError = value
        default:
            break
        }
    }
}

private actor TranslationStreamEmitter {
    private enum Bridge {
        case openAI(OpenAIResponsesSSEBridge)
        case xAI(XAIMessagesSSEBridge)
    }

    private var bridge: Bridge
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var lastEmission = Date()
    private var terminal = false

    init(
        target: TranslationTarget,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        switch target.provider {
        case .openAI:
            bridge = .openAI(OpenAIResponsesSSEBridge(model: target.upstreamModelID))
        case .xAI:
            bridge = .xAI(XAIMessagesSSEBridge())
        }
        self.continuation = continuation
    }

    func feed(_ bytes: Data) throws {
        guard !terminal else { return }
        let frames: [Data]
        switch bridge {
        case .openAI(var value):
            frames = try value.feed(bytes)
            bridge = .openAI(value)
        case .xAI(var value):
            frames = try value.feed(bytes)
            bridge = .xAI(value)
        }
        emit(frames)
    }

    func finish() throws {
        guard !terminal else { return }
        let frames: [Data]
        switch bridge {
        case .openAI(var value):
            frames = try value.finish()
            bridge = .openAI(value)
        case .xAI(var value):
            frames = try value.finish()
            bridge = .xAI(value)
        }
        emit(frames)
        terminal = true
        continuation.finish()
    }

    func pingIfSilent(now: Date = Date()) {
        guard !terminal, now.timeIntervalSince(lastEmission) >= 15 else { return }
        let frame: Data
        switch bridge {
        case .openAI(var value):
            frame = value.ping()
            bridge = .openAI(value)
        case .xAI:
            frame = AnthropicSSE.ping
        }
        continuation.yield(frame)
        lastEmission = now
    }

    func fail(_ error: Error) {
        guard !terminal else { return }
        let message = "Upstream stream failed: \(error)"
        let frames: [Data]
        switch bridge {
        case .openAI(var value):
            frames = value.fail(status: 502, message: message)
            bridge = .openAI(value)
        case .xAI(var value):
            frames = value.fail(status: 502, message: message)
            bridge = .xAI(value)
        }
        emit(frames)
        terminal = true
        continuation.finish()
    }

    func cancel() {
        guard !terminal else { return }
        terminal = true
        continuation.finish()
    }

    private func emit(_ frames: [Data]) {
        guard !frames.isEmpty else { return }
        for frame in frames { continuation.yield(frame) }
        lastEmission = Date()
    }
}
