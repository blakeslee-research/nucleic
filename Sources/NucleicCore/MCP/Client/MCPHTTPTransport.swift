import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct MCPHTTPResponseStream: @unchecked Sendable {
    public let response: HTTPURLResponse
    public let lines: AsyncThrowingStream<String, Error>
    public let cancel: @Sendable () -> Void

    public init(
        response: HTTPURLResponse,
        lines: AsyncThrowingStream<String, Error>,
        cancel: @escaping @Sendable () -> Void = {}
    ) {
        self.response = response
        self.lines = lines
        self.cancel = cancel
    }
}

public protocol MCPHTTPRequestExecuting: Sendable {
    func stream(for request: URLRequest) async throws -> MCPHTTPResponseStream
}

public final class MCPURLSessionRequestExecutor: MCPHTTPRequestExecuting, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    #if canImport(FoundationNetworking)
    /// swift-corelibs-foundation has no `URLSession.bytes(for:)`, so on Linux and Windows the body
    /// streams through a data delegate on a one-request session sharing `session`'s configuration.
    /// Lines split on LF with a trailing CR dropped; empty lines are kept (they end SSE events).
    public func stream(for request: URLRequest) async throws -> MCPHTTPResponseStream {
        let (lines, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let relay = MCPLineStreamDelegate(lines: continuation)
        let streaming = URLSession(
            configuration: session.configuration, delegate: relay, delegateQueue: nil)
        let task = streaming.dataTask(with: request)
        continuation.onTermination = { _ in
            task.cancel()
            streaming.finishTasksAndInvalidate()
        }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<URLResponse, Error>) in
                relay.awaitResponse(waiter)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        guard let response = response as? HTTPURLResponse else {
            task.cancel()
            throw MCPClientError.protocolViolation("MCP HTTP response is not HTTP")
        }
        return MCPHTTPResponseStream(
            response: response, lines: lines, cancel: { task.cancel() })
    }
    #else
    public func stream(for request: URLRequest) async throws -> MCPHTTPResponseStream {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw MCPClientError.protocolViolation("MCP HTTP response is not HTTP")
        }
        final class ProducerBox: @unchecked Sendable {
            let lock = NSLock()
            var task: Task<Void, Never>?
        }
        let box = ProducerBox()
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            box.lock.withLock { box.task = task }
            continuation.onTermination = { _ in task.cancel() }
        }
        return MCPHTTPResponseStream(
            response: response,
            lines: lines,
            cancel: {
                let task = box.lock.withLock { box.task }
                task?.cancel()
            })
    }
    #endif
}

#if canImport(FoundationNetworking)
/// The data delegate behind the FoundationNetworking `stream(for:)`: hands the response to the
/// waiting caller once, then yields the body line by line and finishes (or fails) with the task.
private final class MCPLineStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let lines: AsyncThrowingStream<String, Error>.Continuation
    private var waiter: CheckedContinuation<URLResponse, Error>?
    private var pendingResponse: Result<URLResponse, Error>?
    private var buffer = Data()

    init(lines: AsyncThrowingStream<String, Error>.Continuation) {
        self.lines = lines
    }

    func awaitResponse(_ waiter: CheckedContinuation<URLResponse, Error>) {
        let ready: Result<URLResponse, Error>? = lock.withLock {
            if let pendingResponse {
                self.pendingResponse = nil
                return pendingResponse
            }
            self.waiter = waiter
            return nil
        }
        if let ready { waiter.resume(with: ready) }
    }

    private func deliver(_ result: Result<URLResponse, Error>) {
        let waiter: CheckedContinuation<URLResponse, Error>? = lock.withLock {
            guard let waiter = self.waiter else {
                if pendingResponse == nil { pendingResponse = result }
                return nil
            }
            self.waiter = nil
            return waiter
        }
        waiter?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        deliver(.success(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let complete: [String] = lock.withLock {
            buffer.append(data)
            var out: [String] = []
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                out.append(Self.line(buffer[buffer.startIndex..<newline]))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            return out
        }
        for line in complete { lines.yield(line) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tail: String? = lock.withLock {
            defer { buffer.removeAll() }
            return buffer.isEmpty ? nil : Self.line(buffer[...])
        }
        if let tail { lines.yield(tail) }
        if let error {
            deliver(.failure(error))
            lines.finish(throwing: error)
        } else {
            deliver(.failure(MCPClientError.protocolViolation("MCP HTTP request ended without a response")))
            lines.finish()
        }
        session.finishTasksAndInvalidate()
    }

    private static func line(_ bytes: Data.SubSequence) -> String {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}
#endif

private actor MCPLegacyEndpointPromise {
    private var result: Result<URL, MCPClientError>?
    private var waiters: [UUID: CheckedContinuation<Result<URL, MCPClientError>, Never>] = [:]

    func wait() async throws -> URL {
        if let result { return try result.get() }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedContinuation { continuation in
                if let result {
                    continuation.resume(returning: result)
                } else {
                    waiters[token] = continuation
                }
            }.get()
        } onCancel: {
            Task { await self.cancel(token: token) }
        }
    }

    func resolve(_ result: Result<URL, MCPClientError>) {
        guard self.result == nil else { return }
        self.result = result
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: result) }
    }

    private func cancel(token: UUID) {
        waiters.removeValue(forKey: token)?.resume(
            returning: .failure(.transportClosed("Legacy MCP endpoint wait cancelled")))
    }
}

public final class MCPHTTPTransport: MCPClientTransport, @unchecked Sendable {
    /// A remote server can stream for as long as it likes, and everything it sends is held in
    /// memory until the response completes. These caps bound that: a body or event past them is a
    /// protocol violation, so the session fails instead of the app growing without limit.
    public static let maximumResponseBytes = 8 * 1024 * 1024
    public static let maximumEventBytes = 1024 * 1024

    public let messages: AsyncStream<JSONValue>

    private let url: URL
    private let configuredHeaders: [String: String]
    private let executor: any MCPHTTPRequestExecuting
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let diagnostics = MCPDiagnosticsRing(capacity: 200)
    private let lock = NSLock()
    private var didStart = false
    private var didClose = false
    private var sessionID: String?
    private var protocolVersion: String?
    private var legacyEndpoint: URL?
    private var legacyTask: Task<Void, Never>?
    private var legacyCancel: (@Sendable () -> Void)?

    public init(
        url: URL,
        headers: [String: String] = [:],
        executor: any MCPHTTPRequestExecuting = MCPURLSessionRequestExecutor()
    ) {
        self.url = url
        configuredHeaders = headers
        self.executor = executor
        var captured: AsyncStream<JSONValue>.Continuation!
        messages = AsyncStream { captured = $0 }
        continuation = captured
    }

    public var diagnosticLines: [String] { diagnostics.snapshot }

    public func start() async throws {
        try lock.withLock {
            guard !didClose else { throw MCPClientError.transportClosed(nil) }
            didStart = true
        }
    }

    public func send(_ message: JSONValue) async throws {
        let snapshot = lock.withLock {
            (didStart && !didClose, legacyEndpoint ?? url, legacyEndpoint != nil)
        }
        let (usable, destination, usingLegacy) = snapshot
        guard usable else { throw MCPClientError.transportClosed(diagnosticSummary) }

        if usingLegacy {
            try await sendLegacy(message, to: destination)
            return
        }

        let request = try makeRequest(url: destination, method: "POST", body: message.encodedData())
        let response: MCPHTTPResponseStream
        do {
            response = try await executor.stream(for: request)
        } catch {
            let detail = redacted(error.localizedDescription)
            diagnostics.append("MCP HTTP POST failed: \(detail)")
            throw MCPClientError.transportClosed(detail)
        }

        let method = message["method"]?.stringValue
        let isInitialize = method == "initialize" && message["id"] != nil
        if isInitialize,
            Self.shouldUseLegacy(
                statusCode: response.response.statusCode,
                contentType: response.response.value(forHTTPHeaderField: "Content-Type"))
        {
            response.cancel()
            let endpoint = try await establishLegacyConnection()
            lock.withLock { legacyEndpoint = endpoint }
            try await sendLegacy(message, to: endpoint)
            return
        }

        try await consumeModern(response, outbound: message)
    }

    public func close() async {
        let snapshot: (Task<Void, Never>?, (@Sendable () -> Void)?)? = lock.withLock {
            guard !didClose else { return nil }
            didClose = true
            defer {
                legacyTask = nil
                legacyCancel = nil
            }
            return (legacyTask, legacyCancel)
        }
        guard let (task, cancel) = snapshot else { return }
        task?.cancel()
        cancel?()
        continuation.finish()
    }

    public static func shouldUseLegacy(statusCode: Int, contentType: String?) -> Bool {
        if statusCode == 404 || statusCode == 405 { return true }
        guard (200..<300).contains(statusCode) else { return false }
        let type = contentType?.lowercased() ?? ""
        return !type.contains("application/json") && !type.contains("text/event-stream")
    }

    public static func parseSSE(_ text: String) throws -> [JSONValue] {
        var parser = MCPSSEParser()
        var values: [JSONValue] = []
        for line in text.components(separatedBy: .newlines) {
            for event in try parser.consume(line: line) where event.name != "endpoint" {
                values.append(try JSONValue(parsing: event.data))
            }
        }
        if let event = parser.finish(), event.name != "endpoint" {
            values.append(try JSONValue(parsing: event.data))
        }
        return values
    }

    private func consumeModern(
        _ stream: MCPHTTPResponseStream, outbound: JSONValue
    ) async throws {
        let status = stream.response.statusCode
        let isNotification = outbound["id"] == nil
        if isNotification {
            defer { stream.cancel() }
            guard status == 202 else {
                throw httpError("notification POST returned HTTP \(status)")
            }
            return
        }
        guard (200..<300).contains(status) else {
            stream.cancel()
            throw httpError("request POST returned HTTP \(status)")
        }

        if let id = outbound["id"], outbound["method"]?.stringValue == "initialize" {
            if let value = stream.response.value(forHTTPHeaderField: "Mcp-Session-Id"), !value.isEmpty {
                lock.withLock { sessionID = value }
            }
            try await consumeResponse(stream, matching: try MCPJSONRPCID(jsonValue: id), initialize: true)
        } else if let id = outbound["id"] {
            try await consumeResponse(stream, matching: try MCPJSONRPCID(jsonValue: id), initialize: false)
        }
    }

    private func consumeResponse(
        _ stream: MCPHTTPResponseStream,
        matching requestID: MCPJSONRPCID,
        initialize: Bool
    ) async throws {
        defer { stream.cancel() }
        let type = stream.response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if type.contains("application/json") {
            var body = ""
            var bytes = 0
            for try await line in stream.lines {
                bytes += line.utf8.count + 1
                guard bytes <= Self.maximumResponseBytes else { throw Self.responseTooLarge() }
                if !body.isEmpty { body.append("\n") }
                body.append(line)
            }
            let value: JSONValue
            do { value = try JSONValue(parsing: body) }
            catch { throw MCPClientError.protocolViolation("MCP HTTP response contained invalid JSON") }
            if initialize { rememberProtocolVersion(from: value) }
            continuation.yield(value)
            return
        }
        guard type.contains("text/event-stream") else {
            throw MCPClientError.protocolViolation("Unsupported MCP HTTP content type: \(type)")
        }

        var parser = MCPSSEParser()
        var bytes = 0
        for try await line in stream.lines {
            bytes += line.utf8.count + 1
            guard bytes <= Self.maximumResponseBytes else { throw Self.responseTooLarge() }
            for event in try parser.consume(line: line) {
                guard event.name != "endpoint" else { continue }
                let value = try JSONValue(parsing: event.data)
                if initialize { rememberProtocolVersion(from: value) }
                continuation.yield(value)
                if (try? MCPJSONRPCMessage(jsonValue: value).responseID) == requestID { return }
            }
        }
        if let event = parser.finish(), event.name != "endpoint" {
            let value = try JSONValue(parsing: event.data)
            if initialize { rememberProtocolVersion(from: value) }
            continuation.yield(value)
            if (try? MCPJSONRPCMessage(jsonValue: value).responseID) == requestID { return }
        }
        throw MCPClientError.transportClosed("MCP HTTP event stream ended before the response")
    }

    private func establishLegacyConnection() async throws -> URL {
        let request = try makeRequest(url: url, method: "GET", body: nil)
        let stream: MCPHTTPResponseStream
        do { stream = try await executor.stream(for: request) }
        catch { throw MCPClientError.transportClosed(redacted(error.localizedDescription)) }
        guard (200..<300).contains(stream.response.statusCode),
            stream.response.value(forHTTPHeaderField: "Content-Type")?.lowercased()
                .contains("text/event-stream") == true
        else {
            stream.cancel()
            throw MCPClientError.protocolViolation("Legacy MCP SSE endpoint did not return SSE")
        }

        let endpointPromise = MCPLegacyEndpointPromise()
        let task = Task { [weak self, url, continuation] in
            var parser = MCPSSEParser()
            do {
                for try await line in stream.lines {
                    // The legacy stream is long-lived, so only the per-event cap applies here.
                    for event in try parser.consume(line: line) {
                        if event.name == "endpoint" {
                            if let endpoint = URL(string: event.data, relativeTo: url)?.absoluteURL {
                                await endpointPromise.resolve(.success(endpoint))
                            } else {
                                await endpointPromise.resolve(
                                    .failure(.protocolViolation("Invalid legacy MCP endpoint URL")))
                            }
                        } else if let value = try? JSONValue(parsing: event.data) {
                            self?.rememberProtocolVersion(from: value)
                            continuation.yield(value)
                        }
                    }
                }
                await endpointPromise.resolve(
                    .failure(.transportClosed("Legacy MCP SSE stream ended before endpoint")))
                continuation.finish()
            } catch {
                await endpointPromise.resolve(.failure(.transportClosed(error.localizedDescription)))
                continuation.finish()
            }
        }
        lock.withLock {
            legacyTask = task
            legacyCancel = stream.cancel
        }

        return try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask { try await endpointPromise.wait() }
            group.addTask {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw MCPClientError.timeout(method: "legacy SSE endpoint")
            }
            defer { group.cancelAll() }
            guard let endpoint = try await group.next() else {
                throw MCPClientError.transportClosed(nil)
            }
            return endpoint
        }
    }

    private func sendLegacy(_ message: JSONValue, to endpoint: URL) async throws {
        let request = try makeRequest(url: endpoint, method: "POST", body: message.encodedData())
        let stream = try await executor.stream(for: request)
        if stream.response.statusCode == 202 {
            stream.cancel()
            return
        }
        try await consumeModern(stream, outbound: message)
    }

    private func makeRequest(url: URL, method: String, body: Data?) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in configuredHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let (currentSessionID, currentVersion) = lock.withLock { (sessionID, protocolVersion) }
        if let currentSessionID {
            request.setValue(currentSessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let currentVersion {
            request.setValue(currentVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        return request
    }

    private func rememberProtocolVersion(from message: JSONValue) {
        guard let version = message["result"]?["protocolVersion"]?.stringValue else { return }
        lock.withLock { protocolVersion = version }
    }

    private static func responseTooLarge() -> MCPClientError {
        .protocolViolation(
            "MCP HTTP response exceeded the \(maximumResponseBytes / (1024 * 1024)) MiB limit")
    }

    private func httpError(_ message: String) -> MCPClientError {
        let detail = redacted(message)
        diagnostics.append(detail)
        return .transportClosed(detail)
    }

    private func redacted(_ text: String) -> String {
        var result = text
        for (name, value) in configuredHeaders where name.caseInsensitiveCompare("Authorization") == .orderedSame {
            if !value.isEmpty { result = result.replacingOccurrences(of: value, with: "<redacted>") }
        }
        return result
    }

    private var diagnosticSummary: String? {
        let lines = diagnostics.snapshot
        return lines.isEmpty ? nil : lines.suffix(20).joined(separator: "\n")
    }
}

private struct MCPSSEEvent {
    var name: String?
    var data: String
}

private struct MCPSSEParser {
    private let maximumEventBytes: Int
    private var eventName: String?
    private var dataLines: [String] = []
    private var dataBytes = 0

    init(maximumEventBytes: Int = MCPHTTPTransport.maximumEventBytes) {
        self.maximumEventBytes = maximumEventBytes
    }

    mutating func consume(line: String) throws -> [MCPSSEEvent] {
        let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
        if line.isEmpty {
            guard let event = flush() else { return [] }
            return [event]
        }
        if line.hasPrefix(":" ) { return [] }
        if line.hasPrefix("event:") {
            eventName = fieldValue(String(line.dropFirst(6)))
        } else if line.hasPrefix("data:") {
            let value = fieldValue(String(line.dropFirst(5)))
            dataBytes += value.utf8.count + 1
            // A single event is buffered whole before it can be parsed, so cap it rather than let
            // one unterminated event grow until the process dies.
            guard dataBytes <= maximumEventBytes else {
                throw MCPClientError.protocolViolation(
                    "MCP SSE event exceeded the \(maximumEventBytes / 1024) KiB limit")
            }
            dataLines.append(value)
        }
        return []
    }

    mutating func finish() -> MCPSSEEvent? { flush() }

    private mutating func flush() -> MCPSSEEvent? {
        defer {
            eventName = nil
            dataBytes = 0
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return nil }
        return MCPSSEEvent(name: eventName, data: dataLines.joined(separator: "\n"))
    }

    private func fieldValue(_ value: String) -> String {
        value.first == " " ? String(value.dropFirst()) : value
    }
}

private extension MCPJSONRPCMessage {
    var responseID: MCPJSONRPCID? {
        if case .response(let response) = self { return response.id }
        return nil
    }
}
