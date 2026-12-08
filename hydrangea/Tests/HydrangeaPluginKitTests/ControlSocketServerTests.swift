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

  #if !os(Windows)
  #endif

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
