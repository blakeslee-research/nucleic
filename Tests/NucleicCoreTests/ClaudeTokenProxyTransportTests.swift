import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import Testing

@testable import NucleicCore

struct ClaudeTokenProxyTransportTests {
    @Test func phase1LimitsMatchRemediationPolicy() {
        let limits = ClaudeTokenProxy.LimitPolicy.phase1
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

    #if canImport(Darwin)
    /// Regression: `URLSessionTask.suspend()` is asynchronous, so CFNetwork keeps delivering
    /// `didReceive` callbacks it already read after the bridge suspends the task. The old bridge
    /// treated the first such delivery as `upstreamBufferOverflow` and cancelled the task, which
    /// truncated live SSE turns almost immediately (canary, 2026-08-06). A loopback server bursting
    /// 8 MiB into a slow consumer crosses the suspend watermark and exercises post-suspend
    /// deliveries; every byte must still arrive.
    @Test func liveUpstreamSurvivesBurstDeliveryFasterThanDownstreamDrain() async throws {
        let chunk = Data(repeating: 0x61, count: 16 * 1024)
        let chunkCount = 512  // 8 MiB total
        let server = try LoopbackBurstServer(chunk: chunk, chunkCount: chunkCount)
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

    /// Regression: the upload bridge used to close its bound-pair `InputStream` when a task
    /// completed, while CFNetwork also closes that stream from `RequestBodyStream::cleanup()`.
    /// Concurrent streamed POST completions made the two closes race and crashed canary in
    /// `_CFStreamClose` (2026-08-08). Exercise enough simultaneous uploads to keep cleanup overlap
    /// high; completing every request demonstrates that only the pump's write end is torn down by
    /// the app while CFNetwork retains sole ownership of its read end.
    @Test func liveUpstreamLetsCFNetworkOwnUploadStreamCleanup() async throws {
        let requestCount = 16
        let body = Data(repeating: 0x5a, count: 1024 * 1024)
        let server = try LoopbackEarlyResponseServer(
            requestCount: requestCount, expectedBodyBytes: body.count)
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

    /// Regression: the live transport builds a `StreamingRequestBody` for *every* request, so
    /// `makeUploadPump()`'s "is there a streaming body?" test was always true and URLSession got an
    /// `httpBodyStream` even for a request the client framed with no body at all. CFNetwork then
    /// submits it as a chunked upload on a bodyless method, which api.anthropic.com's edge answers
    /// by resetting the connection — surfacing as `-1005 network connection was lost` and a
    /// self-generated 502 for Claude Code's `GET /api/hello` warmup and `GET /v1/models`
    /// (2026-08-14). Bodyless in ⇒ bodyless out.
    @Test func bodylessRequestForwardsUpstreamWithoutAnUpload() async throws {
        let server = try LoopbackHeadCaptureServer()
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
        try server.waitForCapture()
        let head = try #require(server.capturedHead()).lowercased()
        #expect(head.hasPrefix("get /api/hello http/1.1\r\n"))
        #expect(!head.contains("transfer-encoding"))
        // Chunked framing would still put its `0\r\n\r\n` terminator on the wire even if the
        // header were absent, so assert on the bytes as well as the head.
        #expect(server.trailingBodyBytes() == 0)
    }
    #endif
}

#if canImport(Darwin)
/// Minimal one-shot HTTP/1.1 server: accepts a single connection, reads the request head, then
/// writes a 200 head followed by `chunkCount` copies of `chunk` back-to-back and closes.
private final class LoopbackBurstServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32

    init(chunk: Data, chunkCount: Int) throws {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw TestFailure("socket() failed: \(errno)") }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listenFD, 1) == 0 else {
            close(listenFD)
            throw TestFailure("bind/listen failed: \(errno)")
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &length)
            }
        }
        self.listenFD = listenFD
        self.port = UInt16(bigEndian: assigned.sin_port)

        Thread.detachNewThread {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var noSigpipe: Int32 = 1
            setsockopt(
                client, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))

            var head = Data()
            let terminator = Data("\r\n\r\n".utf8)
            var buffer = [UInt8](repeating: 0, count: 4096)
            while head.range(of: terminator) == nil {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { return }
                head.append(contentsOf: buffer[0..<count])
            }

            let response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            guard Self.writeAll(client, Data(response.utf8)) else { return }
            for _ in 0..<chunkCount {
                guard Self.writeAll(client, chunk) else { return }
            }
        }
    }

    func shutdown() {
        close(listenFD)
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// Concurrent loopback server that sends each response as soon as the request head arrives, then
/// drains the known-size upload before closing. This overlaps URLSession response handling with
/// request-body production and makes all of the tasks enter streamed-body cleanup together.
private final class LoopbackEarlyResponseServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32

    init(requestCount: Int, expectedBodyBytes: Int) throws {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw TestFailure("socket() failed: \(errno)") }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listenFD, Int32(requestCount)) == 0 else {
            close(listenFD)
            throw TestFailure("bind/listen failed: \(errno)")
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &length)
            }
        }
        self.listenFD = listenFD
        self.port = UInt16(bigEndian: assigned.sin_port)

        Thread.detachNewThread {
            for _ in 0..<requestCount {
                let client = accept(listenFD, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread {
                    Self.handle(client, expectedBodyBytes: expectedBodyBytes)
                }
            }
        }
    }

    func shutdown() {
        close(listenFD)
    }

    private static func handle(_ client: Int32, expectedBodyBytes: Int) {
        defer { close(client) }
        var noSigpipe: Int32 = 1
        setsockopt(
            client, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))

        let terminator = Data("\r\n\r\n".utf8)
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while received.range(of: terminator) == nil {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(contentsOf: buffer[0..<count])
        }
        guard let headEnd = received.range(of: terminator)?.upperBound else { return }

        let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        guard writeAll(client, Data(response.utf8)) else { return }

        var bodyBytes = received.distance(from: headEnd, to: received.endIndex)
        while bodyBytes < expectedBodyBytes {
            let count = read(client, &buffer, min(buffer.count, expectedBodyBytes - bodyBytes))
            guard count > 0 else { return }
            bodyBytes += count
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// One-shot loopback server that records exactly what the proxy put on the wire: the request head,
/// and whether any body bytes followed it. Answers 200 as soon as the head is complete, then reads
/// under a short receive timeout so a request that legitimately carries nothing doesn't stall.
private final class LoopbackHeadCaptureServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var head: String?
    private var trailing = 0

    /// Blocks until the connection has been fully observed, so the assertions never race the
    /// capture thread — the proxy's response reaches the client before the server sees EOF.
    func waitForCapture() throws {
        guard finished.wait(timeout: .now() + .seconds(5)) == .success else {
            throw TestFailure("loopback server never finished capturing the request")
        }
    }

    func capturedHead() -> String? { lock.withLock { head } }
    func trailingBodyBytes() -> Int { lock.withLock { trailing } }

    init() throws {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw TestFailure("socket() failed: \(errno)") }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listenFD, 1) == 0 else {
            close(listenFD)
            throw TestFailure("bind/listen failed: \(errno)")
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &length)
            }
        }
        self.listenFD = listenFD
        self.port = UInt16(bigEndian: assigned.sin_port)

        Thread.detachNewThread { [self] in
            defer { finished.signal() }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var noSigpipe: Int32 = 1
            setsockopt(
                client, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))

            let terminator = Data("\r\n\r\n".utf8)
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while received.range(of: terminator) == nil {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { return }
                received.append(contentsOf: buffer[0..<count])
            }
            guard let headEnd = received.range(of: terminator)?.upperBound else { return }
            let captured = String(decoding: received[received.startIndex..<headEnd], as: UTF8.self)
            var after = received.distance(from: headEnd, to: received.endIndex)

            let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = Self.writeAll(client, Data(response.utf8))

            // Bounded: a correctly bodyless request sends nothing more, so this must not block.
            var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(
                client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            while true {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { break }
                after += count
            }

            lock.withLock {
                head = captured
                trailing = after
            }
        }
    }

    func shutdown() {
        close(listenFD)
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
#endif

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
