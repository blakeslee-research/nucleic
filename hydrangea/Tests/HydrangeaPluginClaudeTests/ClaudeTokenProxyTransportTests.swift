import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaPluginKit
import Testing

@testable import HydrangeaPluginClaude

struct ClaudeTokenProxyTransportTests {
    /// The size, timeout and watermark bounds are docs/CONTAINER_STALL_REMEDIATION.md's. The per-token
    /// caps are not the approval listener's 8 and 16: every containerized agent sends the same staged
    /// bearer to this one listener, so a per-token cap is an app-wide cap, and only the service and
    /// global caps bound it.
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
