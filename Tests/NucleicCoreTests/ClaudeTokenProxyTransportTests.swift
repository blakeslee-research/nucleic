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
        #expect(limits.upstreamHeaderDeadline == .seconds(30))
        #expect(limits.streamIdleLease == .seconds(90))
        #expect(limits.transport.outputHighWatermark == 4 * 1024 * 1024)
        #expect(limits.transport.outputLowWatermark == 1024 * 1024)
        #expect(limits.transport.bodyIdleTimeout == .seconds(90))
        #expect(limits.transport.outputIdleTimeout == .seconds(90))
        #expect(limits.transport.pipelinedRequests == 1)
    }

    @Test func upstreamHeaderDeadlineReturns502AndCancelsUpstream() async throws {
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

        #expect((response as? HTTPURLResponse)?.statusCode == 502)
        #expect(String(decoding: body, as: UTF8.self) == "Bad Gateway")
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
