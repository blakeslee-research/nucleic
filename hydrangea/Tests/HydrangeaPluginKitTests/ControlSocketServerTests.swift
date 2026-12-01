import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginKit

#if canImport(Darwin)
  import Darwin
  private let controlTestStreamSocket = SOCK_STREAM
  private func controlTestClose(_ fd: Int32) { _ = Darwin.close(fd) }
#elseif canImport(Musl)
  import Musl
  private let controlTestStreamSocket = Int32(SOCK_STREAM)
  private func controlTestClose(_ fd: Int32) { _ = Musl.close(fd) }
#else
  import Glibc
  private let controlTestStreamSocket = Int32(SOCK_STREAM.rawValue)
  private func controlTestClose(_ fd: Int32) { _ = Glibc.close(fd) }
#endif

@Suite(.serialized) struct ControlSocketServerTests {
  private actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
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

  private actor Count {
    private(set) var value = 0
    func increment() { value += 1 }
  }

  private final class WriterProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: ControlSocketResponseWriter?

    func set(_ writer: ControlSocketResponseWriter) { lock.withLock { self.writer = writer } }
    var emissions: Int { lock.withLock { writer?.debugKeepaliveEmissions ?? -1 } }
    var isOutputWritable: Bool { lock.withLock { writer?.debugIsOutputWritable ?? true } }
  }

  private func server(
    policy: ControlSocketLimitPolicy = .approval
  ) -> ControlSocketServer {
    ControlSocketServer(policy: policy) { request, writer in
      _ = try? await request.body.collect()
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Length", "2"), ("Connection", "keep-alive")])
      try? await writer.writeBody(Data("ok".utf8))
      await writer.finish(close: request.requestsConnectionClose)
    }
  }

  private func connect(port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, controlTestStreamSocket, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    var address = sockaddr_in()
    #if canImport(Darwin)
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        systemConnect(fd, $0)
      }
    }
    guard result == 0 else {
      controlTestClose(fd)
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return fd
  }

  private func systemConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>) -> Int32 {
    #if canImport(Darwin)
      Darwin.connect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
    #elseif canImport(Musl)
      Musl.connect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
    #else
      Glibc.connect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
    #endif
  }

  private func sendRequest(_ fd: Int32, token: String, bodyBytes: Int = 0) throws {
    let request =
      "POST /test HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\n"
      + "Content-Length: \(bodyBytes)\r\n\r\n"
    try sendAll(fd, Data(request.utf8))
  }

  private func sendAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        #if canImport(Darwin)
          let sent = Darwin.send(fd, base + offset, raw.count - offset, 0)
        #else
          let sent = send(fd, base + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
        #endif
        guard sent > 0 else { throw POSIXError(.EIO) }
        offset += sent
      }
    }
  }

  private func receive(_ fd: Int32, timeoutMilliseconds: Int32 = 1_000) -> Data {
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
    guard poll(&descriptor, 1, timeoutMilliseconds) > 0 else { return Data() }
    var bytes = [UInt8](repeating: 0, count: 4096)
    let count = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 4096, 0) }
    return count > 0 ? Data(bytes.prefix(count)) : Data()
  }

  private func receiveHTTPResponse(_ fd: Int32) -> Data {
    var result = Data()
    let separator = Data("\r\n\r\n".utf8)
    for _ in 0..<8 {
      let chunk = receive(fd)
      guard !chunk.isEmpty else { return result }
      result.append(chunk)
      guard let headerRange = result.range(of: separator) else { continue }
      let header = String(decoding: result[..<headerRange.lowerBound], as: UTF8.self)
      let contentLength =
        header.components(separatedBy: "\r\n").compactMap { line -> Int? in
          let parts = line.split(separator: ":", maxSplits: 1)
          guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
          return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
      let bodyOffset = headerRange.upperBound
      if result.count >= bodyOffset + contentLength { return result }
    }
    return result
  }

  private func peerClosed(_ fd: Int32, timeoutMilliseconds: Int32 = 1_000) -> Bool {
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
    guard poll(&descriptor, 1, timeoutMilliseconds) > 0 else { return false }
    var byte: UInt8 = 0
    return recv(fd, &byte, 1, 0) == 0
  }

  private func eventually(
    timeout: Duration = .seconds(2), _ condition: @escaping @Sendable () async -> Bool
  ) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
  }

  @Test func connectionCapRejectsThe129thClient() async throws {
    let service = server()
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    for _ in 0..<128 { clients.append(try connect(port: port)) }
    #expect(await eventually { service.debugConnectionCount == 128 })

    let overflow = try connect(port: port)
    clients.append(overflow)
    let reply = String(decoding: receive(overflow), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 503 Service Unavailable"))
    #expect(service.debugConnectionCount == 128)
  }

  @Test func concurrentTCPStartsShareOneBind() async throws {
    let service = server()
    defer { service.stop() }
    let ports = try await withThrowingTaskGroup(of: UInt16.self) { group in
      for _ in 0..<16 {
        group.addTask { try await service.startTCP(host: "127.0.0.1") }
      }
      var result: [UInt16] = []
      for try await port in group { result.append(port) }
      return result
    }
    #expect(Set(ports).count == 1)
    #expect(service.isTCPListening)
  }

  #if !os(Windows)
    @Test func concurrentUnixStartsShareOneBind() async throws {
      let service = server()
      let path = "/tmp/nuc-cs-\(UUID().uuidString.prefix(8)).sock"
      defer {
        service.stop()
        try? FileManager.default.removeItem(atPath: path)
      }
      let paths = try await withThrowingTaskGroup(of: String.self) { group in
        for _ in 0..<16 { group.addTask { try await service.startUnix(path: path) } }
        var result: [String] = []
        for try await bound in group { result.append(bound) }
        return result
      }
      #expect(Set(paths) == [path])
      #expect(service.isUnixListening(at: path))
    }
  #endif

  @Test func ninthConnectionForBearerTokenGets429() async throws {
    let service = server()
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    for _ in 0..<8 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRequest(fd, token: "same")
    }
    #expect(await eventually { service.debugConnectionCount(token: "same") == 8 })

    let ninth = try connect(port: port)
    clients.append(ninth)
    try sendRequest(ninth, token: "same")
    let reply = String(decoding: receive(ninth), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(reply.contains("Retry-After: 1"))
  }

  @Test func tokenLimitRefusalBodyNamesTheLocalLimitAndCarriesNoToken() async throws {
    let secret = "sk-ant-oat-SECRET-do-not-leak"
    let service = ControlSocketServer(label: "test-listener-body") { request, writer in
      _ = try? await request.body.collect()
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Length", "2"), ("Connection", "keep-alive")])
      try? await writer.writeBody(Data("ok".utf8))
      await writer.finish(close: request.requestsConnectionClose)
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    for _ in 0..<8 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRequest(fd, token: secret)
    }
    #expect(await eventually { service.debugConnectionCount(token: secret) == 8 })

    let ninth = try connect(port: port)
    clients.append(ninth)
    try sendRequest(ninth, token: secret)
    let reply = String(decoding: receiveHTTPResponse(ninth), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(reply.contains("Retry-After: 1"))
    #expect(reply.contains("Connection: close"))
    #expect(reply.lowercased().contains("content-type: application/json"))
    #expect(!reply.contains(secret))

    let parts = reply.components(separatedBy: "\r\n\r\n")
    #expect(parts.count == 2)
    let body = Data((parts.last ?? "").utf8)
    #expect(reply.contains("Content-Length: \(body.count)"))
    let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let error = object?["error"] as? [String: Any]
    #expect(object?["type"] as? String == "error")
    #expect(error?["type"] as? String == "rate_limit_error")
    let message = error?["message"] as? String ?? ""
    #expect(message.contains("Local limit: 8 concurrent requests for this credential"))
    #expect(message.contains("test-listener-body"))
    #expect(message.contains("not the model provider"))
  }

  @Test func localRefusalIsRecordedAgainstTheListenerLabelOnly() async throws {
    let label = "test-listener-recorded"
    let service = ControlSocketServer(label: label) { request, writer in
      _ = try? await request.body.collect()
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Length", "2"), ("Connection", "keep-alive")])
      try? await writer.writeBody(Data("ok".utf8))
      await writer.finish(close: request.requestsConnectionClose)
    }
    #expect(service.label == label)
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    for _ in 0..<8 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRequest(fd, token: "same")
    }
    #expect(await eventually { service.debugConnectionCount(token: "same") == 8 })
    let ninth = try connect(port: port)
    clients.append(ninth)
    try sendRequest(ninth, token: "same")
    _ = receive(ninth)

    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) != nil)
    #expect(
      ControlSocketLocalRejections.shared.hasRecentRejection(label: label, within: 60))
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: "test-listener-other") == nil)
  }

  @Test func rejectionLogLineNamesTheListenerAndTheLimitHit() {
    let policy = ControlSocketLimitPolicy.approval
    let line = ControlSocketLocalLimit.logLine(
      status: 429, rejection: .tokenConnectionLimit,
      limit: ControlSocketLocalLimit.limit(for: .tokenConnectionLimit, policy: policy),
      label: "model-proxy", connections: 9, policy: policy)
    #expect(line.contains("refused with 429 by model-proxy"))
    #expect(line.contains("token-connection-limit"))
    #expect(line.contains("limit 8"))
    #expect(line.contains("9 connections open"))
    #expect(line.contains("service limit 128"))
  }

  @Test func globalHandlerRefusalBodyIsAnApiErrorNamingTheListener() throws {
    let body = ControlSocketLocalLimit.responseBody(
      status: 503, rejection: .globalHandlerLimit, limit: 256, label: "model-proxy")
    let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let error = object?["error"] as? [String: Any]
    #expect(object?["type"] as? String == "error")
    #expect(error?["type"] as? String == "api_error")
    #expect(
      error?["message"] as? String
        == "Local limit: 256 concurrent requests on model-proxy (not the model provider)")
  }

  @Test func localRejectionReaderExpiresAfterTheWindow() {
    final class ManualClock: @unchecked Sendable {
      private let lock = NSLock()
      private var now = Date(timeIntervalSince1970: 1_000)
      func read() -> Date { lock.withLock { now } }
      func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
    }
    let clock = ManualClock()
    let rejections = ControlSocketLocalRejections(clock: { clock.read() })
    #expect(!rejections.hasRecentRejection(label: "model-proxy", within: 60))
    rejections.note(label: "model-proxy")
    clock.advance(59)
    #expect(rejections.hasRecentRejection(label: "model-proxy", within: 60))
    #expect(!rejections.hasRecentRejection(label: "approval", within: 60))
    clock.advance(2)
    #expect(!rejections.hasRecentRejection(label: "model-proxy", within: 60))
    #expect(rejections.lastRejection(label: "model-proxy") == Date(timeIntervalSince1970: 1_000))
  }

  @Test func pipeliningPausesAfterEightRequests() async throws {
    let gate = Gate()
    let count = Count()
    let service = ControlSocketServer { request, writer in
      _ = try? await request.body.collect()
      await count.increment()
      await gate.wait()
      try? await writer.writeHead(
        status: 200, reason: "OK", headers: [("Content-Length", "0")])
      await writer.finish()
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connect(port: port)
    defer { controlTestClose(client) }

    for _ in 0..<8 {
      try sendRequest(client, token: "pipe")
    }
    #expect(await eventually { await count.value == 8 })
    try sendRequest(client, token: "pipe")
    try await Task.sleep(for: .milliseconds(150))
    #expect(await count.value == 8)
    await gate.release()
  }

  @Test func pipelineLimitStillReadsAStreamingRequestBodyToCompletion() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.pipelinedRequests = 1
    let service = ControlSocketServer(policy: policy) { request, writer in
      let body = try? await request.body.collect()
      let count = body?.count ?? -1
      let response = String(count)
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Length", String(response.utf8.count))])
      try? await writer.writeBody(Data(response.utf8))
      await writer.finish()
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connect(port: port)
    defer { controlTestClose(client) }

    try sendRequest(client, token: "split", bodyBytes: 5)
    try await Task.sleep(for: .milliseconds(25))
    try sendAll(client, Data("he".utf8))
    try await Task.sleep(for: .milliseconds(25))
    try sendAll(client, Data("llo".utf8))

    let reply = String(decoding: receiveHTTPResponse(client), as: UTF8.self)
    #expect(reply.hasSuffix("5"))
  }

  @Test func headerAndBodyIdleTimeoutsCloseThePeer() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.headerIdleTimeout = .milliseconds(100)
    policy.bodyIdleTimeout = .milliseconds(100)
    let service = server(policy: policy)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }

    let headerIdle = try connect(port: port)
    defer { controlTestClose(headerIdle) }
    try await Task.sleep(for: .milliseconds(250))
    #expect(peerClosed(headerIdle, timeoutMilliseconds: 250))

    let bodyIdle = try connect(port: port)
    defer { controlTestClose(bodyIdle) }
    try sendAll(
      bodyIdle,
      Data(
        "POST /test HTTP/1.1\r\nHost: localhost\r\n"
          .appending("Authorization: Bearer body\r\nContent-Length: 10\r\n\r\nx")
          .utf8))
    try await Task.sleep(for: .milliseconds(250))
    #expect(peerClosed(bodyIdle, timeoutMilliseconds: 250))
  }

  @Test func sseKeepaliveIsSuppressedAboveOutputWatermark() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.outputLowWatermark = 32 * 1024
    policy.outputHighWatermark = 64 * 1024
    policy.outputIdleTimeout = .seconds(5)
    let probe = WriterProbe()
    let service = ControlSocketServer(policy: policy) { request, writer in
      _ = try? await request.body.collect()
      probe.set(writer)
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Type", "text/event-stream")])
      let keepalive = writer.scheduleKeepalives(
        every: .milliseconds(20), bytes: Data(": keepalive\n\n".utf8))
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<64 {
          group.addTask {
            try? await writer.writeBody(Data(repeating: 120, count: 1024 * 1024))
          }
        }
      }
      keepalive.cancel()
      await writer.finish(close: true)
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connect(port: port)
    defer { controlTestClose(client) }
    var receiveBufferBytes: Int32 = 1_024
    _ = withUnsafePointer(to: &receiveBufferBytes) {
      setsockopt(
        client, SOL_SOCKET, SO_RCVBUF, $0,
        socklen_t(MemoryLayout<Int32>.size))
    }
    try sendRequest(client, token: "sse")

    #expect(await eventually { !probe.isOutputWritable })
    let emissionsAboveWatermark = probe.emissions
    try await Task.sleep(for: .milliseconds(200))
    #expect(!probe.isOutputWritable)
    #expect(probe.emissions == emissionsAboveWatermark)
  }

  @Test func tokenCancellationSettlesNormallyWithoutCancellingPipelinedNeighbor() async throws {
    let started = Count()
    let livingGate = Gate()
    let service = ControlSocketServer { request, writer in
      _ = try? await request.body.collect()
      await started.increment()
      let response: String
      if request.bearerToken == "dying" {
        do {
          try await Task.sleep(for: .seconds(60))
          response = "not-cancelled"
        } catch {
          response = "dying-cancelled"
        }
      } else {
        await livingGate.wait()
        response = Task.isCancelled ? "living-cancelled" : "living-ok"
      }
      try? await writer.writeHead(
        status: 200, reason: "OK",
        headers: [("Content-Length", String(response.utf8.count))])
      try? await writer.writeBody(Data(response.utf8))
      await writer.finish()
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connect(port: port)
    defer { controlTestClose(client) }

    try sendRequest(client, token: "dying")
    try sendRequest(client, token: "living")
    #expect(await eventually { await started.value == 2 })

    service.cancel(token: "dying")
    let cancelledReply = String(decoding: receiveHTTPResponse(client), as: UTF8.self)
    #expect(cancelledReply.contains("dying-cancelled"))
    #expect(service.debugConnectionCount(token: "dying") == 0)
    #expect(service.debugConnectionCount(token: "living") == 1)

    await livingGate.release()
    let livingReply = String(decoding: receiveHTTPResponse(client), as: UTF8.self)
    #expect(livingReply.contains("living-ok"))
  }

  // MARK: - Admission resolver

  /// A request whose header names are sent mixed-case, to show the resolver sees them lower-cased.
  private func sendRaw(_ fd: Int32, path: String = "/test", headers: [(String, String)]) throws {
    var text = "POST \(path) HTTP/1.1\r\nHost: localhost\r\n"
    for (name, value) in headers { text += "\(name): \(value)\r\n" }
    text += "Content-Length: 0\r\n\r\n"
    try sendAll(fd, Data(text.utf8))
  }

  /// A listener answering "ok" (after `gate`, when given, counting each start in `started`).
  private func resolvedServer(
    policy: ControlSocketLimitPolicy = .approval,
    label: String = ControlSocketServer.defaultLabel,
    telemetry: ControlSocketTelemetry = ControlSocketTelemetry(log: nil),
    gate: Gate? = nil,
    started: Count? = nil,
    resolver: @escaping ControlSocketAdmissionResolver
  ) -> ControlSocketServer {
    ControlSocketServer(
      policy: policy, telemetry: telemetry, label: label,
      handler: { request, writer in
        _ = try? await request.body.collect()
        if let started { await started.increment() }
        if let gate, request.path == "/gated" { await gate.wait() }
        try? await writer.writeHead(
          status: 200, reason: "OK",
          headers: [("Content-Length", "2"), ("Connection", "keep-alive")])
        try? await writer.writeBody(Data("ok".utf8))
        await writer.finish(close: request.requestsConnectionClose)
      },
      admissionResolver: resolver)
  }

  /// Keys on the `x-lease` header (lower-cased by the handler); refuses a request without one.
  private static let leaseResolver: ControlSocketAdmissionResolver = { _, _, headers in
    if let lease = headers["x-lease"] { return .key(lease) }
    return .refuse(status: 403, reason: .unauthenticated, detail: "absent")
  }

  @Test func resolverKeysSeparateAdmissionOnOneListener() async throws {
    let service = resolvedServer(resolver: Self.leaseResolver)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    // Every request carries the same bearer; only the lease key tells the sessions apart.
    for lease in ["lease-a", "lease-b"] {
      for _ in 0..<8 {
        let fd = try connect(port: port)
        clients.append(fd)
        try sendRaw(
          fd, headers: [("Authorization", "Bearer shared-bearer"), ("X-Lease", lease)])
      }
    }
    #expect(await eventually { service.debugConnectionCount(token: "lease-a") == 8 })
    #expect(await eventually { service.debugConnectionCount(token: "lease-b") == 8 })
    #expect(service.debugConnectionCount(token: "shared-bearer") == 0)

    let ninthA = try connect(port: port)
    clients.append(ninthA)
    try sendRaw(
      ninthA, headers: [("Authorization", "Bearer shared-bearer"), ("X-Lease", "lease-a")])
    let refused = String(decoding: receive(ninthA), as: UTF8.self)
    #expect(refused.hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(refused.contains("Retry-After: 1"))

    // A third key still has its own budget.
    let firstC = try connect(port: port)
    clients.append(firstC)
    try sendRaw(firstC, headers: [("X-Lease", "lease-c")])
    let admitted = String(decoding: receiveHTTPResponse(firstC), as: UTF8.self)
    #expect(admitted.hasPrefix("HTTP/1.1 200 OK"))
    #expect(service.debugConnectionCount(token: "lease-a") == 8)
    #expect(service.debugConnectionCount(token: "lease-b") == 8)
  }

  @Test func resolverRefusalGets403WithLocalBodyAndNoKeyInLogLine() async throws {
    let label = "test-listener-unauthenticated"
    let bearerSecret = "sk-ant-oat-SECRET-bearer-do-not-leak"
    let leaseSecret = "lease-SECRET-value-do-not-leak"
    let started = Count()
    let telemetry = ControlSocketTelemetry(log: nil)
    let service = resolvedServer(
      label: label, telemetry: telemetry, started: started,
      resolver: { _, _, headers in
        // Only an exact, known value is a key; this one is not, so the request is refused.
        if headers["x-lease"] == "known-lease" { return .key("known-lease") }
        return .refuse(status: 403, reason: .unauthenticated, detail: "unknown")
      })
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connect(port: port)
    defer { controlTestClose(client) }

    try sendRaw(
      client,
      headers: [("Authorization", "Bearer \(bearerSecret)"), ("X-Lease", leaseSecret)])
    let reply = String(decoding: receiveHTTPResponse(client), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 403 Forbidden"))
    #expect(reply.contains("Connection: close"))
    #expect(reply.lowercased().contains("content-type: application/json"))
    #expect(!reply.lowercased().contains("retry-after"))
    #expect(!reply.contains(bearerSecret))
    #expect(!reply.contains(leaseSecret))

    let parts = reply.components(separatedBy: "\r\n\r\n")
    #expect(parts.count == 2)
    let body = Data((parts.last ?? "").utf8)
    #expect(reply.contains("Content-Length: \(body.count)"))
    let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let error = object?["error"] as? [String: Any]
    #expect(object?["type"] as? String == "error")
    #expect(error?["type"] as? String == "permission_error")
    #expect(
      error?["message"] as? String
        == "Local refusal: no valid proxy lease key for this container on \(label) "
        + "(not the model provider)")
    #expect(peerClosed(client))

    // The handler never ran, and telemetry carries the reason and the resolver's word, never a
    // header value. An unauthenticated refusal is not a capacity limit, so it does not set the
    // local-limit flag (see unauthenticatedRefusalDoesNotMarkTheLocalLimitFlag).
    #expect(await started.value == 0)
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
    let snapshot = telemetry.snapshot()
    #expect(snapshot.rejections[.unauthenticated] == 1)
    let event = try #require(snapshot.recent.first { $0.rejection == .unauthenticated })
    #expect(event.kind == .admissionRejection)
    #expect(event.phase == .admission)
    #expect(event.detail == "status_403_key_unknown")
    for line in snapshot.recent.map(\.line) + [snapshot.line] {
      #expect(!line.contains(bearerSecret))
      #expect(!line.contains(leaseSecret))
    }

    // The log line the refusal emits, as the handler builds it.
    let line = ControlSocketLocalLimit.logLine(
      status: 403, rejection: .unauthenticated,
      limit: ControlSocketLocalLimit.limit(for: .unauthenticated, policy: .approval),
      label: label, connections: 1, policy: .approval, keyDetail: "unknown")
    #expect(
      line == "control socket request refused with 403 by \(label) (unauthenticated, key unknown): "
        + "1 connections open, service limit 128")
    // A detail that is not a short word is cut down, so header content cannot ride in on it.
    let hostile = ControlSocketLocalLimit.logLine(
      status: 403, rejection: .unauthenticated, limit: 0, label: label, connections: 1,
      policy: .approval, keyDetail: "Bearer abc.def ghi\r\nX: y")
    #expect(!hostile.contains(" ghi"))
    #expect(!hostile.contains("\r"))
    #expect(!hostile.contains("."))
  }

  @Test func unauthenticatedRefusalDoesNotMarkTheLocalLimitFlag() async throws {
    let label = "test-listener-403-no-flag"
    let service = resolvedServer(label: label, resolver: Self.leaseResolver)
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    // A 403 for the missing key: refused, and the flag stays clear.
    let refusedClient = try connect(port: port)
    clients.append(refusedClient)
    try sendRaw(refusedClient, headers: [])
    let refused = String(decoding: receiveHTTPResponse(refusedClient), as: UTF8.self)
    #expect(refused.hasPrefix("HTTP/1.1 403 Forbidden"))
    #expect(ControlSocketLocalRejections.shared.lastRejection(label: label) == nil)
    #expect(!ControlSocketLocalRejections.shared.hasRecentRejection(label: label, within: 60))

    // A real capacity refusal on the same listener still sets it.
    for _ in 0..<8 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRaw(fd, headers: [("X-Lease", "capped")])
    }
    #expect(await eventually { service.debugConnectionCount(token: "capped") == 8 })
    let ninth = try connect(port: port)
    clients.append(ninth)
    try sendRaw(ninth, headers: [("X-Lease", "capped")])
    #expect(
      String(decoding: receive(ninth), as: UTF8.self).hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(ControlSocketLocalRejections.shared.hasRecentRejection(label: label, within: 60))
  }

  @Test func exemptDecisionBypassesKeyCaps() async throws {
    let gate = Gate()
    let started = Count()
    let service = resolvedServer(
      gate: gate, started: started,
      resolver: { _, path, headers in
        if path == "/gated" { return .exempt }
        if let lease = headers["x-lease"] { return .key(lease) }
        return .refuse(status: 403, reason: .unauthenticated, detail: "absent")
      })
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }
    defer { Task { await gate.release() } }

    // 20 held requests: above both the per-key connection cap (8) and handler cap (16).
    for _ in 0..<20 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRaw(fd, path: "/gated", headers: [])
    }
    #expect(await eventually { await started.value == 20 })
    #expect(service.debugConnectionCount == 20)
    #expect(service.debugConnectionCount(token: "") == 0)

    await gate.release()
    for fd in clients {
      let reply = String(decoding: receiveHTTPResponse(fd), as: UTF8.self)
      #expect(reply.hasPrefix("HTTP/1.1 200 OK"))
    }

    // The same listener still caps a keyed request.
    var keyed: [Int32] = []
    defer { keyed.forEach(controlTestClose) }
    for _ in 0..<8 {
      let fd = try connect(port: port)
      keyed.append(fd)
      try sendRaw(fd, headers: [("X-Lease", "capped")])
    }
    #expect(await eventually { service.debugConnectionCount(token: "capped") == 8 })
    let ninth = try connect(port: port)
    keyed.append(ninth)
    try sendRaw(ninth, headers: [("X-Lease", "capped")])
    #expect(
      String(decoding: receive(ninth), as: UTF8.self).hasPrefix("HTTP/1.1 429 Too Many Requests"))
  }

  @Test func defaultResolverKeepsBearerAdmissionForApprovalPolicy() async throws {
    let service = ControlSocketServer(
      policy: .approval, label: "test-listener-nil-resolver",
      handler: { request, writer in
        _ = try? await request.body.collect()
        try? await writer.writeHead(
          status: 200, reason: "OK",
          headers: [("Content-Length", "2"), ("Connection", "keep-alive")])
        try? await writer.writeBody(Data("ok".utf8))
        await writer.finish(close: request.requestsConnectionClose)
      },
      admissionResolver: nil)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }

    for _ in 0..<8 {
      let fd = try connect(port: port)
      clients.append(fd)
      try sendRequest(fd, token: "same")
    }
    #expect(await eventually { service.debugConnectionCount(token: "same") == 8 })

    let ninth = try connect(port: port)
    clients.append(ninth)
    try sendRequest(ninth, token: "same")
    let reply = String(decoding: receive(ninth), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(reply.contains("Retry-After: 1"))
  }

  @Test func processWideHandlerCapIsPerResolvedKeyAcrossListeners() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.tokenHandlers = 12
    let shared = "lease-\(UUID().uuidString)"
    let gate = Gate()
    let started = Count()
    let resolver: ControlSocketAdmissionResolver = { _, _, _ in .key(shared) }
    let first = resolvedServer(
      policy: policy, label: "test-listener-wide-a", gate: gate, started: started,
      resolver: resolver)
    let second = resolvedServer(
      policy: policy, label: "test-listener-wide-b", gate: gate, started: started,
      resolver: resolver)
    let firstPort = try await first.startTCP(host: "127.0.0.1")
    let secondPort = try await second.startTCP(host: "127.0.0.1")
    defer {
      first.stop()
      second.stop()
    }
    var clients: [Int32] = []
    defer { clients.forEach(controlTestClose) }
    defer { Task { await gate.release() } }

    // Six held handlers on each listener: neither is near 12 alone, together they are at it.
    for port in [firstPort, secondPort] {
      for _ in 0..<6 {
        let fd = try connect(port: port)
        clients.append(fd)
        try sendRaw(fd, path: "/gated", headers: [("Authorization", "Bearer unrelated-\(port)")])
      }
    }
    #expect(await eventually { await started.value == 12 })
    #expect(first.debugConnectionCount(token: shared) == 6)
    #expect(second.debugConnectionCount(token: shared) == 6)

    let extra = try connect(port: firstPort)
    clients.append(extra)
    try sendRaw(extra, path: "/gated", headers: [("Authorization", "Bearer unrelated-extra")])
    let reply = String(decoding: receive(extra), as: UTF8.self)
    #expect(reply.hasPrefix("HTTP/1.1 429 Too Many Requests"))
    #expect(reply.contains("Retry-After: 1"))
    #expect(await started.value == 12)
  }
}
