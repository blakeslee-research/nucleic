import Foundation
import Testing
import HydrangeaCore

@testable import HydrangeaPluginClaude
@testable import NucleicCore

@Suite struct TranslationProxyIntegrationTests {
    struct InjectedStreamFailure: Error {}

    actor ActiveTargetSet {
        private var value = Set<TranslationTarget>()

        func set(_ targets: Set<TranslationTarget>) { value = targets }
        func get() -> Set<TranslationTarget> { value }
    }

    final class Reader: ByteReader, @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data]

        init(_ data: Data) { chunks = [data] }

        func read() async -> Data? { next() }

        private func next() -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return chunks.isEmpty ? nil : chunks.removeFirst()
        }
    }

    final class Writer: ByteWriter, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()

        func write(_ data: Data) async { append(data) }

        private func append(_ data: Data) {
            lock.lock()
            bytes.append(data)
            lock.unlock()
        }

        func close() async {}

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return bytes
        }
    }

    final class Recorder: @unchecked Sendable {
        struct Call: Sendable {
            let baseURL: URL
            let request: ClaudeTokenProxy.UpstreamRequest
        }

        private let lock = NSLock()
        private var storage: [Call] = []

        func append(baseURL: URL, request: ClaudeTokenProxy.UpstreamRequest) {
            lock.lock()
            storage.append(Call(baseURL: baseURL, request: request))
            lock.unlock()
        }

        var calls: [Call] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func target(_ sku: String) throws -> TranslationTarget {
        try #require(TranslationTarget.forSKU(sku, environment: { _ in nil }))
    }

    private func request(
        method: String = "POST",
        path: String = "/v1/messages?beta=true",
        headers: [(String, String)] = [],
        body: Data = Data()
    ) -> Data {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: local\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if !headers.contains(where: { $0.0.caseInsensitiveCompare("content-length") == .orderedSame }) {
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"
        var result = Data(head.utf8)
        result.append(body)
        return result
    }

    private func body(of response: Data) throws -> Data {
        let separator = Data("\r\n\r\n".utf8)
        let range = try #require(response.range(of: separator))
        return Data(response[range.upperBound...])
    }

    private func response(
        status: Int, contentType: String = "text/event-stream", chunks: [Data]
    ) -> ClaudeTokenProxy.UpstreamResponse {
        ClaudeTokenProxy.UpstreamResponse(
            status: status,
            headers: [(name: "content-type", value: contentType)],
            body: AsyncThrowingStream { continuation in
                for chunk in chunks { continuation.yield(chunk) }
                continuation.finish()
            })
    }

    private func frame(_ type: String, _ body: String) -> Data {
        Data("event: \(type)\ndata: \(body)\n\n".utf8)
    }

    private func collect(_ response: ClaudeTokenProxy.UpstreamResponse) async throws -> Data {
        var data = Data()
        for try await chunk in response.body { data.append(chunk) }
        return data
    }

    private func header(
        _ name: String, in headers: [(name: String, value: String)]
    ) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    @Test func dynamicDispatcherUsesZeroLeasePassthroughThenStrictThreeWayRouting() async throws {
        let active = ActiveTargetSet()
        let providerCalls = Recorder()
        let anthropicCalls = Recorder()
        let openAI = try target("gpt-6.1-sol")
        let xAI = try target("grok-build")
        let dispatcher = TranslatingUpstream.makeDispatching(
            activeTranslationTargets: { await active.get() },
            credentials: { _ in ["provider-key"] },
            upstream: { baseURL, request in
                providerCalls.append(baseURL: baseURL, request: request)
                return response(status: 200, chunks: [Data("data: [DONE]\n\n".utf8)])
            },
            anthropicUpstream: { request in
                anthropicCalls.append(
                    baseURL: URL(string: "https://api.anthropic.com")!, request: request)
                return response(
                    status: 201, contentType: "application/octet-stream",
                    chunks: [Data("anthropic".utf8)])
            })

        let opaque = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [], body: Data("not-json".utf8))
        #expect(try await dispatcher(opaque).status == 201)
        #expect(anthropicCalls.calls.first?.request.body == Data("not-json".utf8))
        #expect(providerCalls.calls.isEmpty)

        let passthroughHello = ClaudeTokenProxy.UpstreamRequest(
            method: "HEAD", path: "/api/hello", headers: [], body: Data())
        let passthroughModels = ClaudeTokenProxy.UpstreamRequest(
            method: "GET", path: "/v1/models", headers: [], body: Data())
        #expect(try await dispatcher(passthroughHello).status == 201)
        #expect(try await dispatcher(passthroughModels).status == 201)
        #expect(Array(anthropicCalls.calls.map(\.request.path).suffix(2)) == [
            "/api/hello", "/v1/models",
        ])

        await active.set([openAI])
        let translated = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"gpt-6.1-sol","messages":[],"stream":true}"#.utf8))
        #expect(try await dispatcher(translated).status == 200)
        #expect(providerCalls.calls.count == 1)

        let openAIBackground = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"gpt-6-luna","messages":[],"stream":true}"#.utf8))
        #expect(try await dispatcher(openAIBackground).status == 200)
        let mixedCaseOpenAI = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"GpT-5.6-SoL","messages":[],"stream":true}"#.utf8))
        #expect(try await dispatcher(mixedCaseOpenAI).status == 200)
        #expect(providerCalls.calls.count == 3)

        let claude = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"claude-opus-5-5","messages":[]}"#.utf8))
        #expect(try await dispatcher(claude).status == 201)
        #expect(anthropicCalls.calls.count == 4)

        let unleased = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"grok-build","messages":[]}"#.utf8))
        let unleasedResponse = try await dispatcher(unleased)
        #expect(unleasedResponse.status == 404)
        let unleasedData = try await collect(unleasedResponse)
        let unleasedEnvelope = try JSONValue(parsing: unleasedData)
        #expect(unleasedEnvelope["error"]?["message"]?.stringValue?.contains("grok-build") == true)

        let unknown = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"definitely-unknown","messages":[]}"#.utf8))
        #expect(try await dispatcher(unknown).status == 404)
        let missing = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"messages":[]}"#.utf8))
        #expect(try await dispatcher(missing).status == 400)
        #expect(try await dispatcher(opaque).status == 400)
        #expect(providerCalls.calls.count == 3)
        #expect(anthropicCalls.calls.count == 4)

        let hello = ClaudeTokenProxy.UpstreamRequest(
            method: "HEAD", path: "/api/hello", headers: [], body: Data())
        #expect(try await dispatcher(hello).status == 200)
        #expect(anthropicCalls.calls.count == 4)

        await active.set([xAI])
        #expect(try await dispatcher(translated).status == 404)
        let xAIUpstreamAlias = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"grok-code-fast-1","messages":[],"stream":true}"#.utf8))
        let xAIBackground = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"grok-4.3","messages":[],"stream":true}"#.utf8))
        #expect(try await dispatcher(xAIUpstreamAlias).status == 200)
        #expect(try await dispatcher(xAIBackground).status == 200)
        #expect(providerCalls.calls.count == 5)
    }

    @Test func openAIRequestAndSSETranslateEndToEndThroughProxyServe() async throws {
        let recorder = Recorder()
        let upstream = TranslatingUpstream.make(
            target: try target("gpt-6.1-sol"),
            credentials: { _ in ["sk-real-openai"] },
            upstream: { baseURL, request in
                recorder.append(baseURL: baseURL, request: request)
                return response(status: 200, chunks: [
                    frame("response.created", #"{"type":"response.created","response":{"id":"resp_proxy","model":"gpt-6.1-sol"}}"#),
                    frame("response.output_text.delta", #"{"type":"response.output_text.delta","item_id":"item_1","output_index":0,"delta":"hello"}"#),
                    frame("response.output_text.done", #"{"type":"response.output_text.done","item_id":"item_1","output_index":0,"text":"hello"}"#),
                    frame("response.completed", #"{"type":"response.completed","response":{"id":"resp_proxy","status":"completed","output":[],"usage":{"input_tokens":7,"output_tokens":1}}}"#),
                ])
            })
        let proxy = ClaudeTokenProxy(tokenProvider: { "inbound-claude-oauth" }, upstream: upstream)
        let anthropicBody = Data(#"{"model":"gpt-6.1-sol","max_tokens":64,"messages":[{"role":"user","content":"hi"}],"stream":true}"#.utf8)
        let writer = Writer()

        await proxy.serve(
            reader: Reader(request(
                headers: [
                    ("Authorization", "Bearer inbound-stale"),
                    ("x-api-key", "nucleic-translated"),
                    ("anthropic-version", "2023-06-01"),
                    ("Content-Type", "application/json"),
                ], body: anthropicBody)),
            writer: writer)

        let call = try #require(recorder.calls.first)
        #expect(call.baseURL.absoluteString == "https://api.openai.com")
        #expect(call.request.path == "/v1/responses")
        let auth = call.request.headers.filter {
            $0.name.caseInsensitiveCompare("authorization") == .orderedSame
        }
        #expect(auth.count == 1)
        #expect(auth.first?.value == "Bearer sk-real-openai")
        #expect(!call.request.headers.contains {
            $0.name.caseInsensitiveCompare("x-api-key") == .orderedSame
                || $0.name.lowercased().hasPrefix("anthropic-")
        })
        let translated = try JSONValue(parsing: call.request.body)
        #expect(translated["model"]?.stringValue == "gpt-6.1-sol")
        #expect(translated["stream"]?.boolValue == true)
        #expect(translated["input"]?[0]?["role"]?.stringValue == "user")

        let output = String(decoding: writer.data, as: UTF8.self)
        #expect(output.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(output.contains("event: message_start"))
        #expect(output.contains("event: content_block_delta"))
        #expect(output.contains(#""text":"hello""#))
        #expect(output.contains("event: message_delta"))
        #expect(output.contains("event: message_stop"))
    }

    @Test func transportFailureClosesOpenBlockBeforeDeltaAndTerminalError() async throws {
        let upstream = TranslatingUpstream.make(
            target: try target("gpt-6.1-sol"),
            credentials: { _ in ["key"] },
            upstream: { _, _ in
                ClaudeTokenProxy.UpstreamResponse(
                    status: 200,
                    headers: [(name: "content-type", value: "text/event-stream")],
                    body: AsyncThrowingStream { continuation in
                        continuation.yield(self.frame(
                            "response.created",
                            #"{"type":"response.created","response":{"id":"resp_fail"}}"#))
                        continuation.yield(self.frame(
                            "response.output_text.delta",
                            #"{"type":"response.output_text.delta","item_id":"item","delta":"partial"}"#))
                        continuation.finish(throwing: InjectedStreamFailure())
                    })
            })
        let request = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"gpt-6.1-sol","messages":[],"stream":true}"#.utf8))
        let response = try await upstream(request)
        let output = String(decoding: try await collect(response), as: UTF8.self)
        let blockStop = try #require(output.range(of: "event: content_block_stop"))
        let messageDelta = try #require(output.range(of: "event: message_delta"))
        let error = try #require(output.range(of: "event: error"))
        #expect(blockStop.lowerBound < messageDelta.lowerBound)
        #expect(messageDelta.lowerBound < error.lowerBound)
        #expect(!output.contains("event: message_stop"))
    }

    @Test func streamFalseReturnsAnthropicJSONOnOpenAIAndXAI() async throws {
        let openAICalls = Recorder()
        let openAI = TranslatingUpstream.make(
            target: try target("gpt-6.1-sol"),
            credentials: { _ in ["openai-key"] },
            upstream: { baseURL, request in
                openAICalls.append(baseURL: baseURL, request: request)
                return response(
                    status: 200, contentType: "application/json",
                    chunks: [Data(#"{"id":"resp_json","model":"gpt-6.1-sol","status":"completed","output":[{"type":"message","id":"item_1","content":[{"type":"output_text","text":"hello"}]}],"usage":{"input_tokens":12,"input_tokens_details":{"cached_tokens":2},"output_tokens":3}}"#.utf8)])
            })
        let openAIRequest = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"gpt-6.1-sol","messages":[],"stream":false}"#.utf8))
        let openAIResponse = try await openAI(openAIRequest)
        #expect(header("content-type", in: openAIResponse.headers) == "application/json")
        let openAIData = try await collect(openAIResponse)
        let openAIMessage = try JSONValue(parsing: openAIData)
        #expect(openAIMessage["type"]?.stringValue == "message")
        #expect(openAIMessage["id"]?.stringValue == "msg_json")
        #expect(openAIMessage["content"]?[0]?["text"]?.stringValue == "hello")
        #expect(openAIMessage["stop_reason"]?.stringValue == "end_turn")
        #expect(openAIMessage["usage"]?["input_tokens"]?.intValue == 10)
        #expect(openAIMessage["usage"]?["cache_read_input_tokens"]?.intValue == 2)
        #expect(openAIMessage["usage"]?["output_tokens"]?.intValue == 3)
        let openAICall = try #require(openAICalls.calls.first)
        #expect(try JSONValue(parsing: openAICall.request.body)["stream"]?.boolValue == false)
        #expect(header("accept", in: openAICall.request.headers) == "application/json")

        let xAICalls = Recorder()
        let xAI = TranslatingUpstream.make(
            target: try target("grok-build"),
            credentials: { _ in ["xai-key"] },
            upstream: { baseURL, request in
                xAICalls.append(baseURL: baseURL, request: request)
                return response(
                    status: 200, contentType: "application/json",
                    chunks: [Data(#"{"id":"msg_x","type":"message","role":"assistant","model":"unexpected","content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":2,"output_tokens":1}}"#.utf8)])
            })
        let xAIRequest = ClaudeTokenProxy.UpstreamRequest(
            method: "POST", path: "/v1/messages", headers: [],
            body: Data(#"{"model":"grok-build","messages":[],"stream":false}"#.utf8))
        let xAIResponse = try await xAI(xAIRequest)
        #expect(header("content-type", in: xAIResponse.headers) == "application/json")
        let xAIData = try await collect(xAIResponse)
        let xAIMessage = try JSONValue(parsing: xAIData)
        #expect(xAIMessage["model"]?.stringValue == "grok-code-fast-1")
        #expect(xAIMessage["content"]?[0]?["text"]?.stringValue == "hi")
        #expect(xAIMessage["usage"]?["cache_creation_input_tokens"]?.intValue == 0)
        #expect(xAIMessage["usage"]?["cache_read_input_tokens"]?.intValue == 0)
        let xAICall = try #require(xAICalls.calls.first)
        #expect(try JSONValue(parsing: xAICall.request.body)["stream"]?.boolValue == false)
        #expect(header("accept", in: xAICall.request.headers) == "application/json")
    }

    @Test func localCountTokensAndHelloRoutesNeverReachProvider() async throws {
        let upstream = TranslatingUpstream.make(
            target: try target("gpt-6-luna"),
            credentials: { _ in ["unused"] },
            upstream: { _, _ in
                Issue.record("local route unexpectedly reached the provider")
                return response(status: 500, chunks: [])
            })
        let proxy = ClaudeTokenProxy(tokenProvider: { nil }, upstream: upstream)
        let countBody = Data(#"{"model":"gpt-6-luna","messages":[{"role":"user","content":"count this text"}],"tools":[]}"#.utf8)
        let countWriter = Writer()
        await proxy.serve(
            reader: Reader(request(path: "/v1/messages/count_tokens", body: countBody)),
            writer: countWriter)
        let count = try JSONValue(parsing: body(of: countWriter.data))
        #expect((count["input_tokens"]?.intValue ?? 0) > 0)

        let helloWriter = Writer()
        await proxy.serve(
            reader: Reader(request(method: "HEAD", path: "/api/hello")), writer: helloWriter)
        #expect(String(decoding: helloWriter.data, as: UTF8.self)
            .hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(try body(of: helloWriter.data).isEmpty)
    }

    @Test func upstream401RetriesExactlyOnceWithSecondCredential() async throws {
        let recorder = Recorder()
        let upstream = TranslatingUpstream.make(
            target: try target("gpt-6-luna"),
            credentials: { _ in ["first-key", "second-key", "third-key"] },
            upstream: { baseURL, request in
                recorder.append(baseURL: baseURL, request: request)
                if recorder.calls.count == 1 {
                    return response(
                        status: 401, contentType: "application/json",
                        chunks: [Data(#"{"error":{"type":"invalid_api_key","message":"no"}}"#.utf8)])
                }
                return response(status: 200, chunks: [Data("data: [DONE]\n\n".utf8)])
            })
        let proxy = ClaudeTokenProxy(tokenProvider: { nil }, upstream: upstream)
        let writer = Writer()
        let payload = Data(#"{"model":"gpt-6-luna","max_tokens":8,"messages":[],"stream":true}"#.utf8)
        await proxy.serve(reader: Reader(request(body: payload)), writer: writer)

        let calls = recorder.calls
        #expect(calls.count == 2)
        let bearer = calls.compactMap { call in
            call.request.headers.first {
                $0.name.caseInsensitiveCompare("authorization") == .orderedSame
            }?.value
        }
        #expect(bearer == ["Bearer first-key", "Bearer second-key"])
        #expect(String(decoding: writer.data, as: UTF8.self).contains("event: message_stop"))
    }

    @Test func emptyCredentialsProduceLegibleAnthropicAuthenticationError() async throws {
        let upstream = TranslatingUpstream.make(
            target: try target("gpt-6.1-sol"),
            credentials: { _ in [] },
            upstream: { _, _ in
                Issue.record("credential-less request unexpectedly reached the provider")
                return response(status: 500, chunks: [])
            })
        let proxy = ClaudeTokenProxy(tokenProvider: { nil }, upstream: upstream)
        let writer = Writer()
        let payload = Data(#"{"model":"gpt-6.1-sol","max_tokens":8,"messages":[]}"#.utf8)
        await proxy.serve(reader: Reader(request(body: payload)), writer: writer)

        let output = String(decoding: writer.data, as: UTF8.self)
        #expect(output.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        let envelope = try JSONValue(parsing: body(of: writer.data))
        #expect(envelope["error"]?["type"]?.stringValue == "authentication_error")
        #expect(envelope["error"]?["message"]?.stringValue?.contains("Settings ▸ Control") == true)
    }

    @Test func xAITargetRewritesModelAndPassesAnthropicSSEThrough() async throws {
        let recorder = Recorder()
        let upstream = TranslatingUpstream.make(
            target: try target("grok-build"),
            credentials: { _ in ["xai-real"] },
            upstream: { baseURL, request in
                recorder.append(baseURL: baseURL, request: request)
                return response(status: 200, chunks: [
                    frame("message_start", #"{"type":"message_start","message":{"id":"msg_x","type":"message","role":"assistant","model":"grok-code-fast-1","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}}"#),
                    frame("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":0}}"#),
                    frame("message_stop", #"{"type":"message_stop"}"#),
                ])
            })
        let proxy = ClaudeTokenProxy(tokenProvider: { "claude-token" }, upstream: upstream)
        let writer = Writer()
        let payload = Data(#"{"model":"grok-build","max_tokens":32,"messages":[],"thinking":{"type":"adaptive"},"stream":true}"#.utf8)
        await proxy.serve(
            reader: Reader(request(headers: [("x-api-key", "dummy")], body: payload)),
            writer: writer)

        let call = try #require(recorder.calls.first)
        #expect(call.baseURL.absoluteString == "https://api.x.ai")
        #expect(call.request.path == "/v1/messages")
        let rewritten = try JSONValue(parsing: call.request.body)
        #expect(rewritten["model"]?.stringValue == "grok-code-fast-1")
        #expect(rewritten["thinking"] == nil)
        #expect(call.request.headers.contains {
            $0.name.caseInsensitiveCompare("authorization") == .orderedSame
                && $0.value == "Bearer xai-real"
        })
        let output = String(decoding: writer.data, as: UTF8.self)
        #expect(output.contains("event: message_start"))
        #expect(output.contains("event: message_stop"))
    }

    @Test func credentialResolverHonorsProviderPriorityWithoutProcessMutation() async {
        let sources = TranslationCredentials.Sources(
            grokSubscriptionToken: { "subscription" },
            codexAuthFileAPIKey: { "codex-file-key" },
            xAIControlAPIKey: { "xai-store" },
            openAIControlAPIKey: { "openai-store" },
            environment: { name in
                switch name {
                case "XAI_API_KEY": return "xai-env"
                case "GROK_CODE_XAI_API_KEY": return "grok-env"
                case "OPENAI_API_KEY": return "openai-env"
                default: return nil
                }
            })
        #expect(await TranslationCredentials.resolve(provider: .xAI, sources: sources) == [
            "subscription", "xai-store", "xai-env", "grok-env",
        ])
        #expect(await TranslationCredentials.resolve(provider: .openAI, sources: sources) == [
            "codex-file-key", "openai-store", "openai-env",
        ])

        let duplicates = TranslationCredentials.Sources(
            grokSubscriptionToken: { "same" },
            codexAuthFileAPIKey: { nil },
            xAIControlAPIKey: { " same " },
            openAIControlAPIKey: { nil },
            environment: { _ in "" })
        #expect(await TranslationCredentials.resolve(provider: .xAI, sources: duplicates) == ["same"])
    }

    @Test(.isolatedContainerSettings)
    func sessionReattachCarriesPersistedModelAndResolvedEffort() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-translation-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcriptURL = directory.appendingPathComponent("transcript.jsonl")
        let sessionID = SessionID.generate()
        let writer = try TranscriptWriter(
            url: transcriptURL,
            header: SessionHeader(
                sessionID: sessionID, backend: .claudeCode, worktree: "/tmp", createdAt: now))
        let backend = ScriptedBackend { _, _ in }
        let session = Session(
            id: sessionID, projectID: .generate(), backend: .claudeCode,
            backendSessionID: "native-session", title: "translated resume", status: .idle,
            worktreePath: "/tmp", model: "gpt-6.1-sol", effort: "orchestra",
            transcriptPath: transcriptURL.path, createdAt: now, updatedAt: now)
        let controller = SessionController(
            session: session, backend: backend, transcript: writer, conversational: true,
            now: { now })

        await controller.resume()
        await controller.join()

        let resume = try #require(backend.lastResume)
        #expect(resume.model == "gpt-6.1-sol")
        #expect(resume.effort == "xhigh")
    }

    #if canImport(Network)
    @Test func sharedContainerRegistryKeepsOneSocketAcrossTargetKeyedLeases() async throws {
        let path = "/tmp/nuc-translation-\(UUID().uuidString.prefix(8)).sock"
        let registry = ApprovalServerRegistry()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let openAI = try target("gpt-6.1-sol")
        let xAI = try target("grok-build")

        let acquiredOpenAI = await registry.acquireTokenProxy(
            for: "shared-translation", socketPath: path, target: openAI,
            tokenProvider: { "anthropic-oauth" })
        let acquiredXAI = await registry.acquireTokenProxy(
            for: "shared-translation", socketPath: path, target: xAI,
            tokenProvider: { "anthropic-oauth" })
        #expect(acquiredOpenAI && acquiredXAI)
        #expect(await registry.tokenProxyIsActive(for: "shared-translation", target: openAI))
        #expect(await registry.tokenProxyIsActive(for: "shared-translation", target: xAI))
        #expect(await registry.activeTranslationTargets(for: "shared-translation") == [openAI, xAI])

        await registry.releaseTokenProxy(for: "shared-translation", target: openAI)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(await registry.tokenProxyIsActive(
            for: "shared-translation", target: openAI) == false)
        #expect(await registry.tokenProxyIsActive(for: "shared-translation", target: xAI))
        #expect(await registry.activeTranslationTargets(for: "shared-translation") == [xAI])

        await registry.releaseTokenProxy(for: "shared-translation", target: xAI)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
    #endif
}
