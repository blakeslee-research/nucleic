import Foundation
import NIOCore
import NIOHTTP1
import Testing

@testable import HydrangeaPluginKit

#if canImport(Darwin)
  import Darwin
  private let telemetryStreamSocket = SOCK_STREAM
  private func telemetryClose(_ fd: Int32) { _ = Darwin.close(fd) }
#elseif canImport(Musl)
  import Musl
  private let telemetryStreamSocket = Int32(SOCK_STREAM)
  private func telemetryClose(_ fd: Int32) { _ = Musl.close(fd) }
#else
  import Glibc
  private let telemetryStreamSocket = Int32(SOCK_STREAM.rawValue)
  private func telemetryClose(_ fd: Int32) { _ = Glibc.close(fd) }
#endif

/// Collects telemetry events as they are recorded.
private final class EventBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [ControlSocketTelemetryEvent] = []
  func add(_ event: ControlSocketTelemetryEvent) { lock.withLock { items.append(event) } }
  var events: [ControlSocketTelemetryEvent] { lock.withLock { items } }
  func events(_ kind: ControlSocketFailureKind) -> [ControlSocketTelemetryEvent] {
    events.filter { $0.kind == kind }
  }
}

/// A1 pressure evidence: attribution of each failure kind, bounded counters, and the server's
/// admission, timeout and EOF paths. Nothing here changes a limit, a backlog or a deadline.
@Suite(.serialized) struct ControlSocketTelemetryTests {
  private func quietTelemetry(_ box: EventBox = EventBox()) -> (ControlSocketTelemetry, EventBox) {
    (ControlSocketTelemetry(log: nil, sink: { box.add($0) }), box)
  }

  // MARK: Attribution

  @Test func errnoValuesAreAttributedByPhase() {
    typealias T = ControlSocketTelemetry
    let emfile = T.attribute(IOError(errnoCode: EMFILE, reason: "accept"), phase: .accept)
    #expect(emfile.kind == .fdExhaustion)
    #expect(emfile.errno == EMFILE)
    #expect(emfile.code == Int(EMFILE))
    #expect(emfile.domain == "NIOCore.IOError")

    #expect(T.attribute(IOError(errnoCode: ENFILE, reason: "x"), phase: .accept).kind == .fdExhaustion)
    #expect(T.attribute(IOError(errnoCode: ECONNABORTED, reason: "x"), phase: .accept).kind == .acceptFailure)

    let refused = T.fromErrno(ECONNREFUSED, domain: NSPOSIXErrorDomain, phase: .connect)
    #expect(refused.kind == .unixConnectFailure)
    #expect(T.fromErrno(ENOENT, domain: NSPOSIXErrorDomain, phase: .connect).kind == .unixConnectFailure)
    #expect(T.fromErrno(EMFILE, domain: NSPOSIXErrorDomain, phase: .connect).kind == .unixConnectFailure)
    #expect(T.fromErrno(ETIMEDOUT, domain: NSPOSIXErrorDomain, phase: .connect).kind == .unixConnectFailure)
    // The same errno elsewhere is something else: ENOENT is not a connect failure once connected.
    #expect(T.fromErrno(ENOENT, domain: NSPOSIXErrorDomain, phase: .handler).kind == .other)
    #expect(T.fromErrno(ETIMEDOUT, domain: NSPOSIXErrorDomain, phase: .body).kind == .requestTimeout)

    #expect(T.attribute(IOError(errnoCode: ECONNRESET, reason: "read"), phase: .body).kind == .peerReset)
    #expect(T.attribute(IOError(errnoCode: EPIPE, reason: "write"), phase: .output).kind == .peerReset)
    #expect(T.attribute(ChannelError.eof, phase: .body).kind == .peerEOF)
    #expect(T.attribute(ChannelError.ioOnClosedChannel, phase: .output).kind == .peerEOF)
    #expect(T.attribute(ControlSocketTimeout.bodyIdle, phase: .body).kind == .requestTimeout)
    #expect(T.attribute(ControlSocketServerError.connectionClosed, phase: .body).kind == .peerEOF)
    let large = T.attribute(ControlSocketServerError.requestTooLarge, phase: .body)
    #expect(large.kind == .admissionRejection)
    #expect(large.rejection == .requestTooLarge)
    #expect(T.attribute(HTTPParserError.invalidMethod, phase: .header).kind == .malformedRequest)

    let bind = T.attribute(ControlSocketOwnershipError.uncertain(path: "/p", errno: EACCES), phase: .bootstrap)
    #expect(bind.kind == .bootstrapFailure)
    #expect(bind.errno == EACCES)
    #expect(T.attribute(NSError(domain: NSPOSIXErrorDomain, code: Int(EADDRINUSE)), phase: .bootstrap).kind == .bootstrapFailure)

    #expect(T.isUpstreamFailureStatus(502))
    #expect(T.isUpstreamFailureStatus(504))
    #expect(!T.isUpstreamFailureStatus(429))
    #expect(!T.isUpstreamFailureStatus(200))
  }

  @Test func eventLineCarriesEveryFieldAndNoFreeText() {
    let (telemetry, box) = quietTelemetry()
    telemetry.record(
      kind: .admissionRejection, phase: .accept, connectionID: "abcd1234", transport: .unix,
      generation: 7, errorDomain: "d", errorCode: 3, errno: 24, activeConnections: 128,
      activeHandlers: 9, rejection: .serviceConnectionLimit, elapsedMs: 12.4, detail: "limit_128")
    let line = try! #require(box.events.first).line
    for field in [
      "kind=admission-rejection", "phase=accept", "conn=abcd1234", "transport=unix",
      "generation=7", "error_domain=d", "error_code=3", "errno=24", "active_connections=128",
      "active_handlers=9", "rejection=service-connection-limit", "elapsed_ms=12",
      "detail=limit_128",
    ] {
      #expect(line.contains(field), "missing \(field) in \(line)")
    }
  }

  // MARK: Bounds

  @Test func countersTablesAndRingStayBounded() {
    let (telemetry, _) = quietTelemetry()
    for i in 0..<1_000 {
      telemetry.record(
        kind: .other, phase: .handler, errorDomain: "dom\(i % 100)", errorCode: i % 100)
    }
    let snapshot = telemetry.snapshot()
    #expect(snapshot.totalFailures == 1_000)
    #expect(snapshot.errorCodes.count <= ControlSocketTelemetry.errorCodeCapacity + 1)
    #expect(snapshot.errorCodes["other:overflow"] ?? 0 > 0)
    #expect(snapshot.errorCodes.values.reduce(0, +) == 1_000)
    #expect(snapshot.recent.count == ControlSocketTelemetry.recentCapacity)
    #expect(snapshot.droppedEvents == 1_000 - UInt64(ControlSocketTelemetry.recentCapacity))
    #expect(snapshot.recent.last?.seq == 1_000)
    // phases are a closed set: one kind at one phase is one key however often it happens
    #expect(snapshot.failuresByPhase.count == 1)
  }

  @Test func logLinesAreRateLimitedPerKindWhileCountersKeepCounting() {
    let lines = LineBox()
    let log = LifecycleLog(category: "t", burst: 3, window: 60, clock: { 0 }, sink: { lines.add($0) })
    let telemetry = ControlSocketTelemetry(log: log)
    for _ in 0..<50 { telemetry.record(kind: .peerReset, phase: .body) }
    telemetry.record(kind: .requestTimeout, phase: .header)
    #expect(lines.count == 4)
    #expect(telemetry.snapshot().failures[.peerReset] == 50)
  }

  @Test func histogramBucketsAndQuantiles() {
    var histogram = ControlSocketHistogram()
    for ms in [0.5, 3, 8, 40, 90, 400, 900, 4_000, 20_000, 60_000] { histogram.add(ms) }
    histogram.add(.nan)
    histogram.add(-5)
    #expect(histogram.samples == 12)
    #expect(histogram.counts.count == ControlSocketHistogram.boundsMs.count + 1)
    #expect(histogram.counts.last == 1)
    #expect(histogram.counts.reduce(0, +) == 12)
    #expect(histogram.maxMs == 60_000)
    #expect(histogram.quantileBound(0.5) != nil)
    #expect(histogram.quantileBound(1.0) == nil)  // the maximum is in the overflow bucket
  }

  @Test func bridgeCountsParseAndCorrelate() {
    // The marker is the host's (the guest bridge's log prefix); the plugin only receives it.
    let marker = "nucleic-bridge: active "
    let counts = ControlSocketBridgeCounts.parse(
      "nucleic-bridge: active total=250/256 control=3 proxy=247", marker: marker)
    #expect(counts == ControlSocketBridgeCounts(total: 250, cap: 256, control: 3, proxy: 247))
    #expect(
      ControlSocketBridgeCounts.parse("nucleic-bridge[proxy]: connection=1 closed", marker: marker)
        == nil)
    #expect(
      ControlSocketBridgeCounts.parse("nucleic-bridge: active total=x/256", marker: marker) == nil)
    #expect(
      ControlSocketBridgeCounts.parse("nucleic-bridge: active total=1/256", marker: "") == nil)

    let clock = ClockBox()
    let telemetry = ControlSocketTelemetry(log: nil, nowNanos: { clock.value })
    telemetry.noteBridge(try! #require(counts))
    telemetry.noteBridge(.init(total: 10, cap: 256, control: 1, proxy: 9))
    clock.value = 5_000_000_000
    let snapshot = telemetry.snapshot()
    #expect(snapshot.bridge?.total == 10)
    #expect(snapshot.bridgePeakTotal == 250)
    #expect(snapshot.bridgeAgeMs == 5_000)
    #expect(snapshot.line.contains("bridge=10/256 bridge_peak=250"))
  }

  // MARK: Host-local connect probe

  #if !os(Windows)
    @Test func connectProbeAttributesMissingAndRefusedSockets() throws {
      let missing = "/tmp/nuc-tel-\(UUID().uuidString.prefix(8)).sock"
      let absent = ControlSocketUnixConnectProbe.run(path: missing)
      #expect(!absent.connected)
      #expect(absent.errno == ENOENT)
      #expect(absent.attribution?.kind == .unixConnectFailure)

      // A socket file with nothing listening refuses.
      let stale = "/tmp/nuc-tel-\(UUID().uuidString.prefix(8)).sock"
      defer { unlink(stale) }
      let fd = socket(AF_UNIX, telemetryStreamSocket, 0)
      #expect(fd >= 0)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (i, byte) in stale.utf8.enumerated() { raw[i] = byte }
      }
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      #expect(bound == 0)
      telemetryClose(fd)
      let refused = ControlSocketUnixConnectProbe.run(path: stale)
      #expect(!refused.connected)
      #expect(refused.errno == ECONNREFUSED)
      #expect(refused.attribution?.kind == .unixConnectFailure)
      #expect(refused.attribution?.errno == ECONNREFUSED)

      let (telemetry, box) = quietTelemetry()
      if let attribution = refused.attribution {
        telemetry.record(
          kind: attribution.kind, phase: .connect, errorDomain: attribution.domain,
          errorCode: attribution.code, errno: attribution.errno, elapsedMs: refused.elapsedMs)
      }
      telemetry.observe(.connectProbe, ms: refused.elapsedMs)
      #expect(box.events(.unixConnectFailure).count == 1)
      #expect(telemetry.snapshot().histograms[.connectProbe]?.samples == 1)
    }

    @Test func connectProbeSucceedsAgainstALiveListenerAndCountsAsAClosedConnection() async throws {
      let path = "/tmp/nuc-tel-\(UUID().uuidString.prefix(8)).sock"
      defer {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
      }
      let (telemetry, _) = quietTelemetry()
      let service = ControlSocketServer(telemetry: telemetry) { _, writer in
        await writer.finish()
      }
      _ = try await service.startUnix(path: path)
      defer { service.stop() }
      let result = ControlSocketUnixConnectProbe.run(path: path)
      #expect(result.connected)
      #expect(result.attribution == nil)
      #expect(await eventually { telemetry.snapshot().accepted == 1 })
      #expect(await eventually { telemetry.snapshot().closed == 1 })
      let snapshot = telemetry.snapshot()
      // A probe that sends nothing is not a request: no failure is recorded for it.
      #expect(snapshot.totalFailures == 0, "\(snapshot.recent.map(\.line))")
      #expect(snapshot.histograms[.connectionLifetime]?.samples == 1)
    }
  #endif

  // MARK: Server paths

  private func tcpServer(
    policy: ControlSocketLimitPolicy, telemetry: ControlSocketTelemetry,
    status: Int = 200
  ) -> ControlSocketServer {
    ControlSocketServer(policy: policy, telemetry: telemetry) { request, writer in
      _ = try? await request.body.collect()
      try? await writer.writeHead(
        status: status, reason: "S", headers: [("Content-Length", "0")])
      await writer.finish(close: request.requestsConnectionClose)
    }
  }

  @Test func serviceAdmissionSaturationIsAttributedAndBounded() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.serviceConnections = 3
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: policy, telemetry: telemetry)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }

    var clients: [Int32] = []
    defer { clients.forEach(telemetryClose) }
    for _ in 0..<3 { clients.append(try connectTCP(port)) }
    #expect(await eventually { service.debugConnectionCount == 3 })
    // One at a time, each awaited: the listen backlog equals the policy limit (3), and Darwin
    // does not drop a burst past a full accept queue as Linux does — it leaves the client
    // connected and the server in SYN_RCVD until a SYN-ACK retransmit, seconds later. Waiting
    // for each rejection keeps the queue drained on both platforms.
    for rejected in 1...20 {
      clients.append(try connectTCP(port))
      #expect(await eventually { box.events(.admissionRejection).count == rejected })
    }
    #expect(await eventually { box.events(.admissionRejection).count == 20 })

    let events = box.events(.admissionRejection)
    for event in events {
      #expect(event.phase == .accept)
      #expect(event.rejection == .serviceConnectionLimit)
      #expect(event.activeConnections == 3)
      #expect(event.transport == .tcp)
      #expect(event.generation != nil)
    }
    let snapshot = telemetry.snapshot()
    #expect(snapshot.rejections[.serviceConnectionLimit] == 20)
    #expect(snapshot.peakActiveConnections == 3)
    #expect(snapshot.accepted == 3)
    // The policy is untouched: still three, and the sheddings never grew the table.
    #expect(service.policy.serviceConnections == 3)
    #expect(service.debugConnectionCount == 3)
    #expect(snapshot.recent.count <= ControlSocketTelemetry.recentCapacity)
  }

  @Test func tokenConnectionLimitIsAttributedAs429() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.tokenConnections = 1
    let (telemetry, box) = quietTelemetry()
    let service = ControlSocketServer(policy: policy, telemetry: telemetry) { request, writer in
      _ = try? await request.body.collect()
      try? await Task.sleep(for: .milliseconds(300))
      try? await writer.writeHead(status: 200, reason: "OK", headers: [("Content-Length", "0")])
      await writer.finish()
    }
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let first = try connectTCP(port)
    let second = try connectTCP(port)
    defer {
      telemetryClose(first)
      telemetryClose(second)
    }
    try sendRequest(first, token: "tok-sentinel-7f3a")
    #expect(await eventually { service.debugConnectionCount(token: "tok-sentinel-7f3a") == 1 })
    try sendRequest(second, token: "tok-sentinel-7f3a")
    #expect(await eventually { !box.events(.admissionRejection).isEmpty })
    let event = try #require(box.events(.admissionRejection).first)
    #expect(event.rejection == .tokenConnectionLimit)
    #expect(event.phase == .admission)
    #expect(event.connectionID?.count == 8)
    #expect(event.activeConnections == 2)
    // Never the token itself.
    #expect(!event.line.contains("tok-sentinel-7f3a"))
    #expect(!box.events.map(\.line).joined().contains("Bearer"))
  }

  @Test func headerIdleClientIsAnAttributedRequestTimeout() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.headerIdleTimeout = .milliseconds(80)
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: policy, telemetry: telemetry)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let idle = try connectTCP(port)
    defer { telemetryClose(idle) }
    #expect(await eventually { !box.events(.requestTimeout).isEmpty })
    let event = try #require(box.events(.requestTimeout).first)
    #expect(event.phase == .header)
    #expect(event.errorDomain == "ControlSocketTimeout")
    #expect((event.elapsedMs ?? 0) >= 50)
    #expect(event.detail?.hasSuffix("no_request") == true)
    // The timeout closed it: that close is not also counted as the peer's EOF.
    #expect(await eventually { telemetry.snapshot().closed == 1 })
    #expect(box.events(.peerEOF).isEmpty)
  }

  @Test func bodyIdleIsATimeoutAndPeerCloseMidBodyIsEOF() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.bodyIdleTimeout = .milliseconds(120)
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: policy, telemetry: telemetry)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }

    let stalled = try connectTCP(port)
    defer { telemetryClose(stalled) }
    try sendAll(stalled, Data("POST /t HTTP/1.1\r\nHost: l\r\nContent-Length: 10\r\n\r\nx".utf8))
    #expect(await eventually { !box.events(.requestTimeout).isEmpty })
    #expect(box.events(.requestTimeout).first?.phase == .body)

    let quitter = try connectTCP(port)
    try sendAll(quitter, Data("POST /t HTTP/1.1\r\nHost: l\r\nContent-Length: 10\r\n\r\nx".utf8))
    try await Task.sleep(for: .milliseconds(20))
    telemetryClose(quitter)
    #expect(await eventually { !box.events(.peerEOF).isEmpty })
    let eof = try #require(box.events(.peerEOF).first)
    #expect(eof.phase == .body)
    #expect(eof.detail == "mid_request")
    // A close mid-message is the close, not also a malformed request.
    #expect(box.events(.malformedRequest).isEmpty)
    #expect(ControlSocketTelemetry.isTruncatedByClose(HTTPParserError.invalidEOFState))
    #expect(!ControlSocketTelemetry.isTruncatedByClose(HTTPParserError.invalidMethod))
  }

  @Test func handlerStatusesAndLatencyAreRecorded() async throws {
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: .approval, telemetry: telemetry, status: 502)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }
    let client = try connectTCP(port)
    defer { telemetryClose(client) }
    try sendRequest(client, token: "u")
    _ = receive(client)
    #expect(await eventually { !box.events(.upstreamHTTPFailure).isEmpty })
    let event = try #require(box.events(.upstreamHTTPFailure).first)
    #expect(event.phase == .handler)
    #expect(event.detail == "status_502")
    #expect(await eventually { telemetry.snapshot().histograms[.handlerElapsed]?.samples == 1 })
    #expect(telemetry.snapshot().peakActiveHandlers == 1)
  }

  @Test func bindFailureIsAttributedAtTheBootstrapPhase() async throws {
    #if !os(Windows)
      let (telemetry, box) = quietTelemetry()
      let service = tcpServer(policy: .approval, telemetry: telemetry)
      // A path under a file cannot be a socket directory.
      let blocker = "/tmp/nuc-tel-file-\(UUID().uuidString.prefix(8))"
      FileManager.default.createFile(atPath: blocker, contents: Data())
      defer { try? FileManager.default.removeItem(atPath: blocker) }
      await #expect(throws: (any Error).self) {
        try await service.startUnix(path: blocker + "/s.sock")
      }
      let event = try #require(box.events(.bootstrapFailure).first)
      #expect(event.phase == .bootstrap)
      #expect(event.transport == .unix)
      #expect(event.errorDomain != nil)
    #endif
  }

  // MARK: Real descriptor exhaustion, in a child process

  #if os(Linux)
    /// The child half: lowers its own descriptor limit, then drives a real listener out of
    /// descriptors. A no-op unless the parent started it, so a normal run skips it.
    @Test func childDescriptorExhaustionScenario() async throws {
      guard ProcessInfo.processInfo.environment["CONTROL_SOCKET_TELEMETRY_CHILD"] == "1" else {
        return
      }
      let used = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? 64
      var limit = rlimit(rlim_cur: rlim_t(used + 24), rlim_max: rlim_t(used + 24))
      #expect(setrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0)

      let (telemetry, box) = quietTelemetry()
      let service = tcpServer(policy: .approval, telemetry: telemetry)
      let port = try await service.startTCP(host: "127.0.0.1")
      defer { service.stop() }
      var clients: [Int32] = []
      defer { clients.forEach(telemetryClose) }
      // Each loop iteration costs a client descriptor here and an accepted one in the server.
      for _ in 0..<64 {
        guard let fd = try? connectTCP(port) else { break }
        clients.append(fd)
        // Stop on the server's first EMFILE: past it the process has no descriptor left for the
        // runtime's own timers and threads, which traps instead of reporting anything.
        usleep(5_000)
        if !box.events(.fdExhaustion).isEmpty { break }
      }
      // Hand a few descriptors back so the runtime can keep working while the events are read.
      for fd in clients.suffix(6) { telemetryClose(fd) }
      clients.removeLast(min(6, clients.count))
      let sawExhaustion = await eventually(timeout: .seconds(5)) {
        !box.events(.fdExhaustion).isEmpty
      }
      let event = box.events(.fdExhaustion).first
      let snapshot = telemetry.snapshot()
      print(
        "TELEMETRY_CHILD exhaustion=\(sawExhaustion) phase=\(event?.phase.rawValue ?? "-") "
          + "errno=\(event?.errno.map(String.init) ?? "-") "
          + "transport=\(event?.transport?.rawValue ?? "-") "
          + "failures=\(snapshot.totalFailures) recent=\(snapshot.recent.count) "
          + "bounded=\(snapshot.recent.count <= ControlSocketTelemetry.recentCapacity)")
      #expect(sawExhaustion)
    }

    @Test func realDescriptorExhaustionIsAttributedInAChildProcess() throws {
      guard ProcessInfo.processInfo.environment["CONTROL_SOCKET_TELEMETRY_CHILD"] == nil else {
        return
      }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.arguments = [
        "--testing-library", "swift-testing", "--filter", "childDescriptorExhaustionScenario",
      ]
      var environment = ProcessInfo.processInfo.environment
      environment["CONTROL_SOCKET_TELEMETRY_CHILD"] = "1"
      process.environment = environment
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = FileHandle.nullDevice
      try process.run()
      let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      let line = output.split(separator: "\n").first { $0.hasPrefix("TELEMETRY_CHILD") }
      let text =
        line.map(String.init)
        ?? "<no child line> argv=\(CommandLine.arguments)\n\(output.suffix(2_000))"
      #expect(text.contains("exhaustion=true"), "\(text)")
      #expect(text.contains("phase=accept"), "\(text)")
      #expect(text.contains("errno=\(EMFILE)") || text.contains("errno=\(ENFILE)"), "\(text)")
      #expect(text.contains("bounded=true"), "\(text)")
      #expect(process.terminationStatus == 0, "\(text)")
    }
  #endif

  // MARK: Helpers

  private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var count: Int { lock.withLock { lines.count } }
  }

  private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: UInt64 = 0
    var value: UInt64 {
      get { lock.withLock { _value } }
      set { lock.withLock { _value = newValue } }
    }
  }

  private func connectTCP(_ port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, telemetryStreamSocket, 0)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var address = sockaddr_in()
    #if canImport(Darwin)
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard result == 0 else {
      let code = errno
      telemetryClose(fd)
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return fd
  }

  private func sendRequest(_ fd: Int32, token: String) throws {
    try sendAll(
      fd,
      Data(
        ("POST /t HTTP/1.1\r\nHost: l\r\nAuthorization: Bearer \(token)\r\n"
          + "Content-Length: 0\r\n\r\n").utf8))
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

  private func eventually(
    timeout: Duration = .seconds(3), _ condition: @escaping @Sendable () async -> Bool
  ) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
  }

  // MARK: Keep-alive reaping

  /// A client that sent a request, read the answer and kept the connection open is reaped by the
  /// header deadline as housekeeping: counted, closed, and never a request-timeout failure.
  @Test func anIdleKeepAliveConnectionIsReapedWithoutAFailure() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.headerIdleTimeout = .milliseconds(80)
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: policy, telemetry: telemetry)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }

    let client = try connectTCP(port)
    defer { telemetryClose(client) }
    try sendAll(client, Data("GET /h HTTP/1.1\r\nHost: l\r\n\r\n".utf8))
    #expect(String(decoding: receive(client), as: UTF8.self).hasPrefix("HTTP/1.1 200"))

    #expect(await eventually { telemetry.snapshot().idleKeepAliveClosed == 1 })
    #expect(await eventually { telemetry.snapshot().closed == 1 })
    let snapshot = telemetry.snapshot()
    #expect(snapshot.totalFailures == 0)
    #expect(snapshot.recent.isEmpty)
    #expect(box.events.isEmpty)
    #expect(snapshot.line.contains("idle_keepalive_closed=1"))
    #expect(snapshot.line.contains("failures=[]"))
  }

  /// A second request on the same connection restarts the deadline, and a connection that never
  /// speaks (no request ever) is still the attributed failure, so the two are told apart.
  @Test func onlyAConnectionThatNeverSpokeIsStillARequestTimeout() async throws {
    var policy = ControlSocketLimitPolicy.approval
    policy.headerIdleTimeout = .milliseconds(150)
    let (telemetry, box) = quietTelemetry()
    let service = tcpServer(policy: policy, telemetry: telemetry)
    let port = try await service.startTCP(host: "127.0.0.1")
    defer { service.stop() }

    let silent = try connectTCP(port)
    defer { telemetryClose(silent) }
    let busy = try connectTCP(port)
    defer { telemetryClose(busy) }
    for _ in 0..<2 {
      try sendAll(busy, Data("GET /h HTTP/1.1\r\nHost: l\r\n\r\n".utf8))
      #expect(String(decoding: receive(busy), as: UTF8.self).hasPrefix("HTTP/1.1 200"))
      try await Task.sleep(for: .milliseconds(60))
    }
    #expect(await eventually { !box.events(.requestTimeout).isEmpty })
    #expect(await eventually { telemetry.snapshot().idleKeepAliveClosed == 1 })
    #expect(box.events(.requestTimeout).count == 1)
    let event = try #require(box.events(.requestTimeout).first)
    #expect(event.phase == .header)
    #expect(event.detail?.hasSuffix("no_request") == true)
    #expect(telemetry.snapshot().totalFailures == 1)
  }

  // MARK: Peer pid

  #if !os(Windows)
    /// A client that connects to the Unix socket and never speaks is named by pid on its timeout:
    /// the event, and the log line it renders, carry `peer_pid=` (here the test process itself).
    @Test func headerTimeoutOnAUnixSocketNamesThePeerPid() async throws {
      let path = "/tmp/nuc-tel-\(UUID().uuidString.prefix(8)).sock"
      defer {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
      }
      var policy = ControlSocketLimitPolicy.approval
      policy.headerIdleTimeout = .milliseconds(80)
      let (telemetry, box) = quietTelemetry()
      let service = tcpServer(policy: policy, telemetry: telemetry)
      _ = try await service.startUnix(path: path)
      defer { service.stop() }

      let idle = socket(AF_UNIX, telemetryStreamSocket, 0)
      #expect(idle >= 0)
      defer { telemetryClose(idle) }
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in bytes.enumerated() { raw[index] = byte }
        raw[bytes.count] = 0
      }
      let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(idle, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      #expect(connected == 0)

      #expect(await eventually { !box.events(.requestTimeout).isEmpty })
      let event = try #require(box.events(.requestTimeout).first)
      #expect(event.transport == .unix)
      #expect(event.detail?.hasSuffix("no_request") == true)
      #expect(event.peerPID == getpid())
      #expect(event.line.contains("peer_pid=\(getpid())"))
    }

    @Test func eventsWithoutAPeerPidRenderNoPeerPidField() {
      let (telemetry, _) = quietTelemetry()
      let event = telemetry.record(kind: .requestTimeout, phase: .header, transport: .tcp)
      #expect(event.peerPID == nil)
      #expect(!event.line.contains("peer_pid"))
      let named = telemetry.record(
        kind: .requestTimeout, phase: .header, transport: .unix, peerPID: 4242)
      #expect(named.line.contains("peer_pid=4242"))
    }
  #endif
}
