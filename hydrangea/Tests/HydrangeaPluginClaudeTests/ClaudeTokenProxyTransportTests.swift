import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaPluginKit
import Testing

@testable import HydrangeaPluginClaude

struct ClaudeTokenProxyTransportTests {
    /// The size, timeout and watermark bounds are docs/CONTAINER_STALL_REMEDIATION.md's. The per-token
    /// caps are not the approval listener's 8 and 16. Admission counts them per admission key: a
    /// request with a valid lease key is counted per lease (a per-session cap), but a request
    /// without one (legacy mode, the default for the first release) is counted against its staged
    /// bearer, which every containerized agent shares on this one listener, so for those requests a
    /// per-token cap is still an app-wide cap and only the service and global caps bound it.
    @Test func phase1LimitsMatchRemediationPolicy() {
        let limits = ClaudeTokenProxy.LimitPolicy.phase1
        #expect(limits.transport.serviceConnections == 128)
        #expect(limits.transport.tokenConnections == 64)
        #expect(limits.transport.tokenHandlers == 64)
        #expect(limits.transport.globalHandlers == 256)
        #expect(limits.transport.maximumHeaderBytes == 64 * 1024)
        #expect(limits.maximumRequestBodyBytes == 32 * 1024 * 1024)
        #expect(limits.maximumBufferedInputBytes == 64 * 1024 * 1024)
        #expect(limits.transport.maximumRequestBytes == (64 * 1024) + (32 * 1024 * 1024))
        #expect(limits.upstreamHeaderDeadline == .seconds(300))
        #expect(
            Double(limits.upstreamHeaderDeadline.components.seconds)
                < ClaudeTokenProxy.upstreamRequestTimeout)
        #expect(limits.streamIdleLease == .seconds(90))
        #expect(limits.transport.outputHighWatermark == 4 * 1024 * 1024)
        #expect(limits.transport.outputLowWatermark == 1024 * 1024)
        #expect(limits.transport.bodyIdleTimeout == .seconds(90))
        #expect(limits.transport.outputIdleTimeout == .seconds(90))
        #expect(limits.transport.pipelinedRequests == 1)
    }

    /// Holds upstream calls open and counts how many arrived, so a test can keep N requests in
    /// flight at once and release them together.
    private actor HeldUpstream {
        private(set) var entered = 0
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            entered += 1
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            open = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private func heldProxy(
        _ hold: HeldUpstream, listenerLabel: String = ClaudeTokenProxy.listenerLabel
    ) -> ClaudeTokenProxy {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.listenerLabel = listenerLabel
        return ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                await hold.enter()
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
            },
            limitPolicy: limits)
    }

    private func sharedBearerSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 128
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration)
    }

    /// `token` is per test: handler admission is process-wide per bearer, so two of these tests
    /// running in parallel with one bearer would share its 64 handlers.
    private func sharedBearerRequest(port: UInt16, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        // Every containerized agent sends this one staged token, so admission sees one bearer.
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func waitUntilEntered(_ hold: HeldUpstream, count: Int) async throws {
        for _ in 0..<2_000 {
            if await hold.entered >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure("only \(await hold.entered) of \(count) requests reached the upstream")
    }

    @Test func twentyConcurrentRequestsWithTheSameBearerAreAllAdmitted() async throws {
        let hold = HeldUpstream()
        let proxy = heldProxy(hold)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let session = sharedBearerSession()
        defer { session.invalidateAndCancel() }
        let request = sharedBearerRequest(port: port, token: "shared-staged-token-twenty")

        let calls = (0..<20).map { _ in
            Task { try await session.data(for: request).1 as? HTTPURLResponse }
        }
        try await waitUntilEntered(hold, count: 20)
        await hold.release()
        for call in calls {
            #expect(try await call.value?.statusCode == 200)
        }
    }

    @Test func sixtyFifthConcurrentRequestWithTheSameBearerIsRefusedLocally() async throws {
        let hold = HeldUpstream()
        // A label of its own, so this refusal does not mark the process-wide model-proxy label that
        // the stream decoder's tests read.
        let label = "test-model-proxy-\(UUID().uuidString.prefix(8))"
        let proxy = heldProxy(hold, listenerLabel: label)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let session = sharedBearerSession()
        defer { session.invalidateAndCancel() }
        let request = sharedBearerRequest(port: port, token: "shared-staged-token-sixty-five")

        let calls = (0..<64).map { _ in
            Task { try await session.data(for: request).1 as? HTTPURLResponse }
        }
        try await waitUntilEntered(hold, count: 64)

        let (body, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 429)
        let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        #expect(error?["type"] as? String == "rate_limit_error")
        let message = error?["message"] as? String ?? ""
        #expect(message.contains("Local limit: 64 concurrent requests"))
        #expect(message.contains(label))
        #expect(!message.contains("shared-staged-token-sixty-five"))
        #expect(
            ControlSocketLocalRejections.shared.hasRecentRejection(label: label, within: 60))

        await hold.release()
        for call in calls {
            #expect(try await call.value?.statusCode == 200)
        }
    }

    @Test func upstreamHeaderDeadlineReturns504AndCancelsUpstream() async throws {
        let cancellation = CancellationObservation()
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.upstreamHeaderDeadline = .milliseconds(25)
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                do {
                    try await Task.sleep(for: .seconds(60))
                    throw TestFailure("upstream unexpectedly completed")
                } catch {
                    cancellation.markCancelled()
                    throw error
                }
            },
            limitPolicy: limits)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 504)
        #expect(String(decoding: body, as: UTF8.self) == "Gateway Timeout")
        #expect(cancellation.wasCancelled)
    }

    @Test func multiMiBRequestBodyStreamsIntoUpstreamWithoutAggregateData() async throws {
        let received = RequestBodyObservation()
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { request in
                received.recordAggregateDataBytes(request.body.count)
                while let chunk = try await request.nextStreamingBodyChunk() {
                    received.record(chunk)
                }
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [],
                    body: AsyncThrowingStream { $0.finish() })
            })
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let bodySize = 4 * 1024 * 1024
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x5a, count: bodySize)
        let (_, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(received.aggregateDataBytes == 0)
        #expect(received.totalBytes == bodySize)
        #expect(received.chunkCount > 1)
        #expect(received.largestChunk < bodySize)
    }

    @Test func requestBeyondProcessBufferedInputBudgetReturns503() async throws {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.maximumBufferedInputBytes = 64 * 1024
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                throw TestFailure("over-budget request reached upstream")
            },
            limitPolicy: limits)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x41, count: 128 * 1024)
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        #expect(String(decoding: body, as: UTF8.self) == "Service Unavailable")
    }

    @Test func requestBeyondGatewayLimitReturnsStructured413() async throws {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        // Force the rejection in ControlSocketHTTPHandler, before the proxy handler sees a body.
        // This was formerly a bare socket close, which Claude could misreport as auth or exit 1.
        limits.transport.maximumRequestBytes = 512
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                throw TestFailure("oversized request reached upstream")
            },
            limitPolicy: limits)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x41, count: 1024)
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 413)
        let error = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let detail = error?["error"] as? [String: Any]
        #expect(detail?["type"] as? String == "request_too_large")
        #expect(detail?["message"] as? String == ClaudeTokenProxy.requestTooLargeMessage)
    }

    @Test func requestBeyondProxyBodyLimitReturnsStructured413() async throws {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        // Leave the outer transport ample headroom so this exercises the proxy's own declared-body
        // guard. Both size boundaries must produce the same response.
        limits.maximumRequestBodyBytes = 64
        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                throw TestFailure("oversized request reached upstream")
            },
            limitPolicy: limits)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x42, count: 1024)
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 413)
        let error = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let detail = error?["error"] as? [String: Any]
        #expect(detail?["type"] as? String == "request_too_large")
        #expect(detail?["message"] as? String == ClaudeTokenProxy.requestTooLargeMessage)
    }

    // MARK: - Live upstream over a loopback fake (Darwin and Linux)

    /// Regression: `URLSessionTask.suspend()` is asynchronous, so CFNetwork keeps delivering
    /// `didReceive` callbacks it already read after the bridge suspends the task. The old bridge
    /// treated the first such delivery as `upstreamBufferOverflow` and cancelled the task, which
    /// truncated live SSE turns almost immediately (canary, 2026-08-06). A loopback server bursting
    /// 8 MiB into a slow consumer crosses the suspend watermark and exercises post-suspend
    /// deliveries; every byte must still arrive.
    @Test func liveUpstreamSurvivesBurstDeliveryFasterThanDownstreamDrain() async throws {
        let chunk = Data(repeating: 0x61, count: 16 * 1024)
        let chunkCount = 512  // 8 MiB total
        let server = try await LoopbackHTTPFake(.burst(chunk: chunk, count: chunkCount))
        defer { server.shutdown() }

        let upstream = ClaudeTokenProxy.makeLiveUpstream(base: "http://127.0.0.1:\(server.port)")
        let request = ClaudeTokenProxy.UpstreamRequest(
            method: "GET", path: "/v1/stream", headers: [], body: Data())
        let response = try await upstream(request)
        #expect(response.status == 200)

        var received = 0
        var pulls = 0
        for try await piece in response.body {
            received += piece.count
            pulls += 1
            // Stay slower than the burst so the buffer fills past the suspend watermark.
            if pulls.isMultiple(of: 8) { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(received == chunk.count * chunkCount)
    }

    /// The proxy end to end over its live upstream: a multi-MiB client upload reaches the upstream
    /// byte for byte (through Darwin's bound-stream-pair pump; on corelibs, collected under the body
    /// cap first), re-bearered on the way up, and the upstream's streamed response comes back to the
    /// client whole.
    @Test func liveUpstreamPumpsAStreamedUploadAndStreamsTheResponseBack() async throws {
        let upload = Data((0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let events = (0..<64).map { Data("event: e\ndata: \($0)\n\n".utf8) }
        let server = try await LoopbackHTTPFake(.echoAfterUpload(chunks: events))
        defer { server.shutdown() }

        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: ClaudeTokenProxy.makeLiveUpstream(
                base: "http://127.0.0.1:\(server.port)"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = upload
        request.setValue("Bearer stale", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(body == events.reduce(Data(), +))
        #expect(server.observation.receivedUploads == [upload])
        let head = try #require(server.observation.requestHeads.first).lowercased()
        #expect(head.hasPrefix("post /v1/messages http/1.1\r\n"))
        #expect(head.contains("authorization: bearer fresh\r\n"))
        #expect(!head.contains("bearer stale"))
    }

    /// Regression: the upload bridge used to close its bound-pair `InputStream` when a task
    /// completed, while CFNetwork also closes that stream from `RequestBodyStream::cleanup()`.
    /// Concurrent streamed POST completions made the two closes race and crashed canary in
    /// `_CFStreamClose` (2026-08-08). Exercise enough simultaneous uploads to keep cleanup overlap
    /// high; completing every request demonstrates that only the pump's write end is torn down by
    /// the app while CFNetwork retains sole ownership of its read end. On corelibs the same load,
    /// from an in-process client sharing URLSession's one work queue with the proxy's upstream, is
    /// the regression for a body stream that blocked that queue waiting on the client (A2 P8).
    @Test func liveUpstreamLetsCFNetworkOwnUploadStreamCleanup() async throws {
        let requestCount = 16
        let body = Data(repeating: 0x5a, count: 1024 * 1024)
        let server = try await LoopbackHTTPFake(.respondOnHead)
        defer { server.shutdown() }

        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: ClaudeTokenProxy.makeLiveUpstream(
                base: "http://127.0.0.1:\(server.port)"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<requestCount {
                group.addTask {
                    var request = URLRequest(
                        url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
                    request.httpMethod = "POST"
                    request.httpBody = body
                    let (_, response) = try await URLSession.shared.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                }
            }
            try await group.waitForAll()
        }
    }

    /// A chunked upload past the proxy's body cap fails promptly over the live upstream (the client
    /// sees an error status or a closed connection) and never reaches the upstream whole, rather
    /// than hanging on a body nobody will finish reading.
    @Test func liveUpstreamFailsAnUploadPastTheBodyCapWithoutHanging() async throws {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.maximumRequestBodyBytes = 256 * 1024
        let server = try await LoopbackHTTPFake(.echoAfterUpload(chunks: [Data("ok".utf8)]))
        defer { server.shutdown() }

        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: ClaudeTokenProxy.makeLiveUpstream(
                base: "http://127.0.0.1:\(server.port)"),
            limitPolicy: limits)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        // A body stream carries no length, so the client frames it chunked: the cap is only
        // discovered while reading.
        request.httpBodyStream = InputStream(data: Data(repeating: 0x43, count: 1024 * 1024))
        let upload = request
        let status: Int? = try await withThrowingTaskGroup(of: Int?.self) { group in
            group.addTask {
                let response = try? await URLSession.shared.data(for: upload).1
                return (response as? HTTPURLResponse)?.statusCode ?? -1
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }

        let finished = try #require(status, "the over-cap upload hung")
        #expect(finished != 200)
        #expect(server.observation.receivedUploads.isEmpty)
    }

    /// Regression: the live transport builds a `StreamingRequestBody` for *every* request, so
    /// `makeUploadPump()`'s "is there a streaming body?" test was always true and URLSession got an
    /// `httpBodyStream` even for a request the client framed with no body at all. CFNetwork then
    /// submits it as a chunked upload on a bodyless method, which api.anthropic.com's edge answers
    /// by resetting the connection — surfacing as `-1005 network connection was lost` and a
    /// self-generated 502 for Claude Code's `GET /api/hello` warmup and `GET /v1/models`
    /// (2026-08-14). Bodyless in ⇒ bodyless out.
    @Test func bodylessRequestForwardsUpstreamWithoutAnUpload() async throws {
        let server = try await LoopbackHTTPFake(.respondOnHead)
        defer { server.shutdown() }

        let proxy = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: ClaudeTokenProxy.makeLiveUpstream(
                base: "http://127.0.0.1:\(server.port)"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/hello")!)
        request.httpMethod = "GET"
        let (_, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        try await server.observation.wait { !$0.requestHeads.isEmpty }
        // A correctly bodyless request sends nothing more; give a stray upload time to show up.
        try await Task.sleep(for: .milliseconds(300))
        let head = try #require(server.observation.requestHeads.first).lowercased()
        #expect(head.hasPrefix("get /api/hello http/1.1\r\n"))
        #expect(!head.contains("transfer-encoding"))
        // Chunked framing would still put its `0\r\n\r\n` terminator on the wire even if the
        // header were absent, so assert on the bytes as well as the head.
        #expect(server.observation.trailingBytes == 0)
    }

    // MARK: - Listener ownership (A1, docs/INCIDENT_2026-10-23_CANARY_JETSAM.md)

    /// A listener whose proxy is gone must still answer with a status: the incident's clients saw
    /// a bare EOF (`error_status: null`). The owner holds the proxy for the listener's lifetime, so
    /// this path is an invariant failure, and it is counted.
    @Test func orphanedListenerAnswers503AndRecordsTheInvariantFailure() async throws {
        let before = ClaudeTokenProxy.orphanedHandlerInvariant.total
        var proxy: ClaudeTokenProxy? = ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in throw TestFailure("an orphaned listener must not reach upstream") })
        weak var released = proxy
        let port = try await proxy!.start()
        let transport = try #require(await proxy!.transportForTesting)
        defer { transport.stop() }
        proxy = nil
        for _ in 0..<200 where released != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released == nil)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let (body, response) = try await URLSession.shared.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        #expect(String(decoding: body, as: UTF8.self) == "Service Unavailable")
        #expect(ClaudeTokenProxy.orphanedHandlerInvariant.total > before)
    }

    #if !os(Windows)
    @Test func unixListenerReportsTheSocketItBoundUntilItsStopHasCleanedUp() async throws {
        let path = "/tmp/nuc-tpx-\(UUID().uuidString.prefix(8)).sock"
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        let proxy = ClaudeTokenProxy(tokenProvider: { "fresh" }, upstream: { _ in throw TestFailure("unused") })
        let bound = try await proxy.start(unixSocketPath: path)
        #expect(bound.path == path)
        #expect(bound.ownsPath)
        #expect(await proxy.unixListenerState() == bound)

        await proxy.stopAndWait()
        #expect(await proxy.unixListenerState() == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!FileManager.default.fileExists(atPath: path + ".lock"))

        // The same proxy binds again (a repair keeps its owner's leases and object).
        let rebound = try await proxy.start(unixSocketPath: path)
        #expect(rebound.ownsPath)
        await proxy.stopAndWait()
    }

    @Test func secondProxyCannotTakeALivePathFromTheFirst() async throws {
        let path = "/tmp/nuc-tpx-\(UUID().uuidString.prefix(8)).sock"
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        let first = ClaudeTokenProxy(tokenProvider: { "fresh" }, upstream: { _ in throw TestFailure("unused") })
        let second = ClaudeTokenProxy(tokenProvider: { "fresh" }, upstream: { _ in throw TestFailure("unused") })
        let owned = try await first.start(unixSocketPath: path)

        await #expect(throws: (any Error).self) {
            try await second.start(unixSocketPath: path)
        }
        #expect(await first.unixListenerState()?.ownsPath == true)
        #expect(await first.unixListenerState()?.boundIdentity == owned.boundIdentity)

        // A failed second proxy stopping must not unlink the first's socket.
        await second.stopAndWait()
        #expect(await first.unixListenerState()?.ownsPath == true)
        await first.stopAndWait()
        #expect(!FileManager.default.fileExists(atPath: path))
    }
    #endif
}

private final class CancellationObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private final class RequestBodyObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var aggregateBytes = 0
    private var total = 0
    private var chunks = 0
    private var largest = 0

    var aggregateDataBytes: Int { lock.withLock { aggregateBytes } }
    var totalBytes: Int { lock.withLock { total } }
    var chunkCount: Int { lock.withLock { chunks } }
    var largestChunk: Int { lock.withLock { largest } }

    func recordAggregateDataBytes(_ count: Int) {
        lock.withLock { aggregateBytes = count }
    }

    func record(_ chunk: Data) {
        lock.withLock {
            total += chunk.count
            chunks += 1
            largest = max(largest, chunk.count)
        }
    }
}

private struct TestFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Per-lease keys (the model proxy's admission resolver)

/// Each test here that holds requests open uses its own bearer and its own listener label: handler
/// admission is process-wide per admission key, and the tests run in parallel.
extension ClaudeTokenProxyTransportTests {
    private func rawRequest(
        path: String = "/v1/messages", bearer: String, leaseKey: String?,
        leaseHeaderName: String = ClaudeTokenProxy.leaseKeyHeader
    ) -> String {
        var head = "POST \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(bearer)\r\n"
        if let leaseKey { head += "\(leaseHeaderName): \(leaseKey)\r\n" }
        return head + "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
    }

    private func status(of response: String) -> Int? {
        let statusLine = response.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = statusLine.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    private func body(of response: String) -> String {
        guard let range = response.range(of: "\r\n\r\n") else { return "" }
        return String(response[range.upperBound...])
    }

    private func keyedRequest(port: UInt16, bearer: String, leaseKey: String?) -> URLRequest {
        var request = sharedBearerRequest(port: port, token: bearer)
        if let leaseKey {
            request.setValue(leaseKey, forHTTPHeaderField: ClaudeTokenProxy.leaseKeyHeader)
        }
        return request
    }

    private func describe(_ decision: ControlSocketAdmissionDecision) -> String {
        switch decision {
        case .key(let key): "key(\(key))"
        case .exempt: "exempt"
        case .refuse(let status, let reason, let detail): "refuse(\(status),\(reason),\(detail))"
        }
    }

    #if !os(Windows)
    /// Two containers, two listeners: a key issued by B's listener means nothing to A's. A refuses
    /// it locally with 403 and its own body, and A's upstream is never called.
    @Test func requestWithAnotherContainersLeaseKeyIsRefused() async throws {
        let pathA = leaseKeySocketPath()
        let pathB = leaseKeySocketPath()
        defer {
            leaseKeyRemoveSocket(pathA)
            leaseKeyRemoveSocket(pathB)
        }
        let labelA = leaseKeyTestLabel("container-a")
        let upstreamA = LeaseKeyUpstreamRecorder()
        let upstreamB = LeaseKeyUpstreamRecorder()
        let proxyA = leaseKeyProxy(label: labelA, upstream: upstreamA.upstream)
        let proxyB = leaseKeyProxy(
            label: leaseKeyTestLabel("container-b"), upstream: upstreamB.upstream)
        // A key A never issued is an *unknown* key on A: the default legacy mode admits it against
        // the bearer by design (see `absentOrUnknownKeyAdmittedInLegacyModeAndRefusedWhenRequired`),
        // so the refusal this test is about is required mode's.
        proxyA.leaseKeyMode = .required
        proxyB.leaseKeyMode = .required
        _ = try await proxyA.start(unixSocketPath: pathA)
        _ = try await proxyB.start(unixSocketPath: pathB)
        let keyA = proxyA.leaseKeys.issue(lessee: "anthropic|session-a")
        let keyB = proxyB.leaseKeys.issue(lessee: "anthropic|session-b")

        let bearer = "staged-cross-container"
        let crossedRequest = rawRequest(bearer: bearer, leaseKey: keyB)
        let ownRequestA = rawRequest(bearer: bearer, leaseKey: keyA)
        let ownRequestB = rawRequest(bearer: bearer, leaseKey: keyB)
        let crossed = await Task.detached {
            leaseKeyUnixExchange(path: pathA, request: crossedRequest)
        }.value
        #expect(status(of: crossed) == 403)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(body(of: crossed).utf8)) as? [String: Any])
        let error = object["error"] as? [String: Any]
        #expect(error?["type"] as? String == "permission_error")
        #expect((error?["message"] as? String ?? "").contains(labelA))
        #expect(!crossed.contains(keyB))
        #expect(!crossed.contains(bearer))
        #expect(upstreamA.count == 0, "the upstream was never called")

        // Each key still works on its own listener.
        let own = await Task.detached {
            leaseKeyUnixExchange(path: pathA, request: ownRequestA)
        }.value
        #expect(status(of: own) == 200)
        let ownB = await Task.detached {
            leaseKeyUnixExchange(path: pathB, request: ownRequestB)
        }.value
        #expect(status(of: ownB) == 200)
        #expect(upstreamA.count == 1)
        #expect(upstreamB.count == 1)

        await proxyA.stopAndWait()
        await proxyB.stopAndWait()
    }
    #endif

    /// The per-lease cap tests use a cap of 4, not phase 1's 64: the transport and kit suites run in
    /// one process whose handler admission is process-wide (256), and holding 64 + 1 requests here
    /// next to the kit suites' held requests could meet the global cap first and answer 503 where
    /// the test expects the 429 of the per-key cap.
    private static let leaseCap = 4

    private func cappedHeldProxy(_ hold: HeldUpstream, listenerLabel: String) -> ClaudeTokenProxy {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.listenerLabel = listenerLabel
        limits.transport.tokenConnections = Self.leaseCap
        limits.transport.tokenHandlers = Self.leaseCap
        return ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                await hold.enter()
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
            },
            limitPolicy: limits)
    }

    /// A container whose lease is at its per-lease request cap does not hold back another
    /// container's listener: the caps are counted per lease key, not per staged bearer.
    @Test func containerAtItsCapDoesNotAffectAnotherContainer() async throws {
        let cap = Self.leaseCap
        let holdA = HeldUpstream()
        let holdB = HeldUpstream()
        let proxyA = cappedHeldProxy(holdA, listenerLabel: leaseKeyTestLabel("cap-container-a"))
        let proxyB = cappedHeldProxy(holdB, listenerLabel: leaseKeyTestLabel("cap-container-b"))
        let portA = try await proxyA.start()
        let portB = try await proxyB.start()
        defer {
            Task {
                await proxyA.stop()
                await proxyB.stop()
            }
        }
        let keyA = proxyA.leaseKeys.issue(lessee: "anthropic|session-a")
        let keyB = proxyB.leaseKeys.issue(lessee: "anthropic|session-b")
        let session = sharedBearerSession()
        defer { session.invalidateAndCancel() }
        // One staged bearer for both containers, as in production; admission must not key on it.
        let bearer = "staged-cap-container-\(UUID().uuidString.prefix(8))"
        let requestA = keyedRequest(port: portA, bearer: bearer, leaseKey: keyA)
        let requestB = keyedRequest(port: portB, bearer: bearer, leaseKey: keyB)

        let callsA = (0..<cap).map { _ in
            Task { try await session.data(for: requestA).1 as? HTTPURLResponse }
        }
        try await waitUntilEntered(holdA, count: cap)
        let (_, overflow) = try await session.data(for: requestA)
        #expect((overflow as? HTTPURLResponse)?.statusCode == 429)

        let callB = Task { try await session.data(for: requestB).1 as? HTTPURLResponse }
        try await waitUntilEntered(holdB, count: 1)

        await holdA.release()
        await holdB.release()
        for call in callsA {
            #expect(try await call.value?.statusCode == 200)
        }
        #expect(try await callB.value?.statusCode == 200)
    }

    /// On one shared listener, a lease at its cap does not hold back another lease.
    @Test func leaseAtCapDoesNotAffectAnotherLeaseOnSameListener() async throws {
        let cap = Self.leaseCap
        let hold = HeldUpstream()
        let proxy = cappedHeldProxy(hold, listenerLabel: leaseKeyTestLabel("cap-lease"))
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let busy = proxy.leaseKeys.issue(lessee: "anthropic|session-busy")
        let quiet = proxy.leaseKeys.issue(lessee: "anthropic|session-quiet")
        let session = sharedBearerSession()
        defer { session.invalidateAndCancel() }
        let bearer = "staged-cap-lease-\(UUID().uuidString.prefix(8))"
        let busyRequest = keyedRequest(port: port, bearer: bearer, leaseKey: busy)

        let calls = (0..<cap).map { _ in
            Task { try await session.data(for: busyRequest).1 as? HTTPURLResponse }
        }
        try await waitUntilEntered(hold, count: cap)
        let (_, overflow) = try await session.data(for: busyRequest)
        #expect((overflow as? HTTPURLResponse)?.statusCode == 429)

        let quietCall = Task {
            try await session.data(
                for: keyedRequest(port: port, bearer: bearer, leaseKey: quiet)
            ).1 as? HTTPURLResponse
        }
        try await waitUntilEntered(hold, count: cap + 1)

        await hold.release()
        for call in calls {
            #expect(try await call.value?.statusCode == 200)
        }
        #expect(try await quietCall.value?.statusCode == 200)
    }

    /// The lease header never reaches the upstream, resolved or not, on the genuine lane (the broker
    /// overwrites `Authorization`) and on a lane with no broker token (a translated listener), over
    /// the live transport and the in-memory serve path; a key sent as the bearer goes too.
    @Test func leaseKeyHeaderIsStrippedBeforeUpstream() async throws {
        for (lane, provider) in [
            ("genuine", { "fresh" } as ClaudeTokenProxy.TokenProvider),
            ("translated", { nil } as ClaudeTokenProxy.TokenProvider),
        ] {
            let recorder = LeaseKeyUpstreamRecorder()
            let proxy = leaseKeyProxy(
                label: leaseKeyTestLabel("strip-\(lane)"), tokenProvider: provider,
                upstream: recorder.upstream)
            let port = try await proxy.start()
            let key = proxy.leaseKeys.issue(lessee: "\(lane)|session-strip")
            let bearer = "staged-strip-\(lane)"

            // The header, in another case than the canonical spelling.
            var lowered = sharedBearerRequest(port: port, token: bearer)
            lowered.setValue(key, forHTTPHeaderField: "x-hydrangea-proxy-lease")
            let (_, first) = try await URLSession.shared.data(for: lowered)
            #expect((first as? HTTPURLResponse)?.statusCode == 200, "\(lane)")

            // The key as the bearer.
            let asBearer = sharedBearerRequest(port: port, token: key)
            let (_, second) = try await URLSession.shared.data(for: asBearer)
            #expect((second as? HTTPURLResponse)?.statusCode == 200, "\(lane)")

            // The in-memory path.
            let writer = LeaseKeyRecordingWriter()
            await proxy.serve(
                reader: LeaseKeyOneShotReader(rawRequest(bearer: bearer, leaseKey: key)),
                writer: writer)
            #expect(writer.text.hasPrefix("HTTP/1.1 200"), "\(lane)")

            #expect(recorder.count == 3, "\(lane)")
            for headers in recorder.headers {
                #expect(!headers.contains {
                    $0.name.caseInsensitiveCompare(ClaudeTokenProxy.leaseKeyHeader) == .orderedSame
                }, "\(lane)")
                #expect(!headers.contains { $0.value.contains(key) }, "\(lane)")
                let authorization = headers.filter {
                    $0.name.caseInsensitiveCompare("authorization") == .orderedSame
                }.map(\.value)
                if lane == "genuine" { #expect(authorization == ["Bearer fresh"]) }
            }
            await proxy.stop()
        }
    }

    /// No key, or a key this listener does not know: admitted against the bearer in the default
    /// legacy mode (a stale key must not stop a request that worked before lease keys), refused with
    /// 403 once a key is required.
    @Test func absentOrUnknownKeyAdmittedInLegacyModeAndRefusedWhenRequired() async throws {
        let recorder = LeaseKeyUpstreamRecorder()
        let label = leaseKeyTestLabel("mode")
        let proxy = leaseKeyProxy(label: label, upstream: recorder.upstream)
        #expect(proxy.leaseKeyMode == .legacyAllowsAbsent)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let key = proxy.leaseKeys.issue(lessee: "anthropic|session-mode")
        let bearer = "staged-mode-\(UUID().uuidString.prefix(8))"

        let (_, legacy) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: nil))
        #expect((legacy as? HTTPURLResponse)?.statusCode == 200)
        let (_, unknownLegacy) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: "hpl1_unknown"))
        #expect((unknownLegacy as? HTTPURLResponse)?.statusCode == 200)

        proxy.leaseKeyMode = .required
        #expect(proxy.leaseKeyMode == .required)
        let (absentBody, absent) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: nil))
        #expect((absent as? HTTPURLResponse)?.statusCode == 403)
        let object = try JSONSerialization.jsonObject(with: absentBody) as? [String: Any]
        #expect((object?["error"] as? [String: Any])?["type"] as? String == "permission_error")
        let (_, unknownRequired) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: "hpl1_unknown"))
        #expect((unknownRequired as? HTTPURLResponse)?.statusCode == 403)
        let (_, keyed) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: key))
        #expect((keyed as? HTTPURLResponse)?.statusCode == 200)
        #expect(
            recorder.count == 3,
            "the legacy, the unknown-key (admitted while legacy) and the keyed request reached the upstream")

        // The decisions themselves, including today's empty-bearer key.
        let keys = proxy.leaseKeys
        func decide(_ headers: [String: String], _ mode: ClaudeTokenProxy.LeaseKeyMode) -> String {
            describe(ClaudeTokenProxy.admissionDecision(
                path: "/v1/messages", headers: headers, leaseKeys: keys, mode: mode,
                onLegacyAdmit: { _ in }))
        }
        #expect(decide([:], .legacyAllowsAbsent) == "key()")
        #expect(decide(["authorization": "Bearer abc"], .legacyAllowsAbsent) == "key(abc)")
        #expect(decide(["Authorization": "Bearer abc"], .legacyAllowsAbsent) == "key(abc)")
        #expect(decide(["authorization": "Basic abc"], .legacyAllowsAbsent) == "key()")
        #expect(decide([:], .required) == "refuse(403,unauthenticated,absent)")

        // Legacy mode: an unknown key is admitted exactly like an absent one, against the bearer the
        // kit derives (a stale key sent as the bearer is never carried into the admission key).
        #expect(decide(["x-hydrangea-proxy-lease": "nope"], .legacyAllowsAbsent) == "key()")
        #expect(
            decide(["x-hydrangea-proxy-lease": "nope", "authorization": "Bearer abc"], .legacyAllowsAbsent)
                == "key(abc)")
        #expect(decide(["authorization": "Bearer hpl1_nope"], .legacyAllowsAbsent) == "key()")
        // Required mode: an unknown key is still refused, with its own word.
        #expect(decide(["x-hydrangea-proxy-lease": "nope"], .required)
            == "refuse(403,unauthenticated,unknown)")
        #expect(decide(["authorization": "Bearer hpl1_nope"], .required)
            == "refuse(403,unauthenticated,unknown)")
        #expect(decide(["authorization": "bearer hpl1_nope"], .required)
            == "refuse(403,unauthenticated,unknown)", "the scheme compares case-insensitively")

        let leaseID = try #require(keys.resolve(presented: key))
        #expect(decide(["X-Hydrangea-Proxy-Lease": key], .required) == "key(lease:\(leaseID))")
        #expect(decide(["authorization": "Bearer \(key)"], .required) == "key(lease:\(leaseID))")
        #expect(decide(["authorization": "bearer \(key)"], .required) == "key(lease:\(leaseID))")
        #expect(decide(["x-hydrangea-proxy-lease": key], .legacyAllowsAbsent) == "key(lease:\(leaseID))")
        #expect(!decide(["x-hydrangea-proxy-lease": key], .required).contains(key))
    }

    /// The legacy callback names which of the two it was, so the line can tell them apart.
    @Test func legacyAdmitCallbackNamesAbsentOrUnknown() {
        let keys = ClaudeProxyLeaseKeys()
        var heard: [ClaudeTokenProxy.LegacyAdmitReason] = []
        func decide(_ headers: [String: String]) {
            _ = ClaudeTokenProxy.admissionDecision(
                path: "/v1/messages", headers: headers, leaseKeys: keys, mode: .legacyAllowsAbsent,
                onLegacyAdmit: { heard.append($0) })
        }
        decide([:])
        decide(["x-hydrangea-proxy-lease": "stale"])
        decide(["authorization": "Bearer hpl1_stale"])
        let key = keys.issue(lessee: "anthropic|callback")
        decide(["x-hydrangea-proxy-lease": key])
        #expect(heard == [.absent, .unknown, .unknown], "a resolved key is not a legacy admission")
    }

    /// Host-run and translation proxies never issue keys but share the resolver: they admit key-less
    /// requests as before and say nothing, while a proxy whose table has issued a key logs the
    /// `[legacy-admit]` line (with `absent` or `unknown`), and keeps doing so after `revokeAll`.
    @Test func legacyAdmitLineOnlyWhereKeysAreInUse() async throws {
        let bearer = "staged-legacy-line-\(UUID().uuidString.prefix(8))"

        // Never issued: admission unchanged, no line.
        let quietLog = LeaseKeyRecordingLog()
        let quietRecorder = LeaseKeyUpstreamRecorder()
        let quiet = leaseKeyProxy(
            label: leaseKeyTestLabel("legacy-quiet"), upstream: quietRecorder.upstream, log: quietLog)
        let quietPort = try await quiet.start()
        defer { Task { await quiet.stop() } }
        for presented in [nil, "hpl1_stale"] {
            let (_, response) = try await URLSession.shared.data(
                for: keyedRequest(port: quietPort, bearer: bearer, leaseKey: presented))
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }
        #expect(quietRecorder.count == 2)
        #expect(!quiet.leaseKeys.hasEverIssued)
        #expect(!quietLog.lines.contains { $0.hasPrefix("[legacy-admit]") })

        // Has issued a key: the first key-less request logs its line, saying which it was.
        let loudLabel = leaseKeyTestLabel("legacy-loud")
        let loudLog = LeaseKeyRecordingLog()
        let loud = leaseKeyProxy(
            label: loudLabel, upstream: LeaseKeyUpstreamRecorder().upstream, log: loudLog)
        let loudPort = try await loud.start()
        defer { Task { await loud.stop() } }
        let key = loud.leaseKeys.issue(lessee: "anthropic|legacy-loud")
        #expect(loud.leaseKeys.hasEverIssued)
        let (_, stale) = try await URLSession.shared.data(
            for: keyedRequest(port: loudPort, bearer: bearer, leaseKey: "hpl1_stale"))
        #expect((stale as? HTTPURLResponse)?.statusCode == 200)
        #expect(loudLog.lines.contains {
            $0 == ClaudeTokenProxy.legacyAdmitLine(label: loudLabel, reason: .unknown, more: 0)
        })

        // Revoking everything does not reset the flag.
        loud.leaseKeys.revokeAll()
        #expect(loud.leaseKeys.hasEverIssued)
        #expect(!loudLog.lines.contains { $0.contains(key) || $0.contains(bearer) })
    }

    /// The health route is exempt: no key needed, a stray one ignored, even when keys are required.
    @Test func healthRouteNeedsNoLeaseKey() async throws {
        let recorder = LeaseKeyUpstreamRecorder()
        let proxy = leaseKeyProxy(label: leaseKeyTestLabel("health"), upstream: recorder.upstream)
        proxy.leaseKeyMode = .required
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let health = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__proxy/health")!)
        let (_, plain) = try await URLSession.shared.data(for: health)
        #expect((plain as? HTTPURLResponse)?.statusCode == 200)

        var stray = health
        stray.setValue("hpl1_unknown", forHTTPHeaderField: ClaudeTokenProxy.leaseKeyHeader)
        let (_, withStray) = try await URLSession.shared.data(for: stray)
        #expect((withStray as? HTTPURLResponse)?.statusCode == 200)
        #expect(recorder.count == 0)
        #expect(describe(ClaudeTokenProxy.admissionDecision(
            path: "/__proxy/health?probe=1", headers: [:], leaseKeys: proxy.leaseKeys,
            mode: .required, onLegacyAdmit: { _ in })) == "exempt")
    }

    /// Nothing the proxy's own log sink records or the proxy answers carries a key or a bearer: not
    /// the legacy line (for an unknown or an absent key), not the 403 answers of required mode, not
    /// a served keyed request.
    ///
    /// This does NOT see the kit's own refusal log line: that goes to the kit's internal
    /// `controlSocketLog`, which this test has no seam to observe. That line is covered at the kit
    /// (`ControlSocketServerTests.resolverRefusalGets403WithLocalBodyAndNoKeyInLogLine`, which builds
    /// it with the real `ControlSocketLocalLimit.logLine` and a hostile detail).
    @Test func proxyLogAndAnswersNeverContainTheKey() async throws {
        let log = LeaseKeyRecordingLog()
        let recorder = LeaseKeyUpstreamRecorder()
        let label = leaseKeyTestLabel("redaction")
        let proxy = leaseKeyProxy(label: label, upstream: recorder.upstream, log: log)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let key = proxy.leaseKeys.issue(lessee: "anthropic|session-redaction")
        let foreign = ClaudeProxyLeaseKeys().issue(lessee: "anthropic|elsewhere")
        let bearer = "staged-redaction-\(UUID().uuidString.prefix(8))"

        var answers: [String] = []
        for presented in [foreign, "hpl1_unknown-\(bearer)", key, nil] {
            let (data, _) = try await URLSession.shared.data(
                for: keyedRequest(port: port, bearer: bearer, leaseKey: presented))
            answers.append(String(decoding: data, as: UTF8.self))
        }
        proxy.leaseKeyMode = .required
        for presented in [foreign, nil] {
            let (refused, _) = try await URLSession.shared.data(
                for: keyedRequest(port: port, bearer: bearer, leaseKey: presented))
            answers.append(String(decoding: refused, as: UTF8.self))
        }

        let lines = log.lines
        // The first key-less admission of an issuing proxy logs one line (the foreign key is
        // unknown here); the rest of the minute is counted, not logged.
        #expect(lines.contains {
            $0 == ClaudeTokenProxy.legacyAdmitLine(label: label, reason: .unknown, more: 0)
                && $0.hasPrefix("[legacy-admit] ")
        })
        for text in lines + answers + [String(describing: proxy.leaseKeys)] {
            #expect(!text.contains(key))
            #expect(!text.contains(foreign))
            #expect(!text.contains(bearer))
            #expect(!text.contains("hpl1_"))
        }
    }

    @Test func legacyAdmitLineIsRateLimitedAndCountsTheRest() {
        let counter = ClaudeTokenProxy.LegacyAdmissionCounter(interval: .seconds(60))
        let start = ContinuousClock.now
        #expect(counter.note(now: start) == 0)
        #expect(counter.note(now: start + .seconds(1)) == nil)
        #expect(counter.note(now: start + .seconds(59)) == nil)
        #expect(counter.note(now: start + .seconds(61)) == 2)
        #expect(counter.total == 4)
        #expect(
            ClaudeTokenProxy.legacyAdmitLine(label: "model-proxy", reason: .absent, more: 2)
                == "[legacy-admit] model-proxy admitted a request, lease key absent (+2 more)")
        #expect(
            ClaudeTokenProxy.legacyAdmitLine(label: "model-proxy", reason: .unknown, more: 0)
                == "[legacy-admit] model-proxy admitted a request, lease key unknown (+0 more)")
    }

    /// A served keyed request is attributed to its own lessee when a leased observer is set; a
    /// request without a key still reports to the listener-wide observer.
    @Test func keyedRequestIsAttributedToItsLessee() async throws {
        let recorder = LeaseKeyUpstreamRecorder()
        let proxy = leaseKeyProxy(label: leaseKeyTestLabel("attribution"), upstream: recorder.upstream)
        let attributed = LeaseKeyRecordingLog()
        await proxy.setCredentialServedObserver { attributed.record("every-lessee:\($0)") }
        await proxy.setLeasedCredentialServedObserver { _, lessee in
            attributed.record("lessee:\(lessee)")
        }
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let key = proxy.leaseKeys.issue(lessee: "anthropic|session-attributed")
        let bearer = "staged-attribution-\(UUID().uuidString.prefix(8))"

        _ = try await URLSession.shared.data(for: keyedRequest(port: port, bearer: bearer, leaseKey: key))
        _ = try await URLSession.shared.data(for: keyedRequest(port: port, bearer: bearer, leaseKey: nil))
        #expect(attributed.lines == [
            "lessee:anthropic|session-attributed",
            "every-lessee:\(ClaudeTokenProxy.credentialConsumer)",
        ])
    }
}
