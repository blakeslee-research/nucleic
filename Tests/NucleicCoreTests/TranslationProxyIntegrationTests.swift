import Foundation
import Testing
import HydrangeaCore

@testable import HydrangeaPluginClaude
@testable import NucleicCore

@Suite struct TranslationProxyIntegrationTests {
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

    #if canImport(Network)
    #endif
}
