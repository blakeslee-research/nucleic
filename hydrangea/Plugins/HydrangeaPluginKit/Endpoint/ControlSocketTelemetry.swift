import Foundation
import NIOCore
import NIOHTTP1

#if canImport(Darwin)
  import Darwin
#elseif canImport(Musl)
  import Musl
#elseif canImport(Glibc)
  import Glibc
#endif

// Pressure evidence for the control-socket transport (A2 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md).
//
// This is observation only. The thread count, listen backlog, admission limits and deadlines are the
// policy's and the server's, and nothing here reads a counter back to change them: a capacity change
// needs its own evidence-backed proposal.
//
// What the numbers are, and are not:
//  * "active connections" is the admission table's size, the connections this process has accepted
//    and not yet closed. It is NOT the kernel's listen backlog (connections the kernel completed but
//    this process has not yet accepted); nothing in user space reads that portably, and no field
//    here claims to.
//  * Every collection is bounded: counters are keyed by enums, the errno table holds at most
//    `errorCodeCapacity` distinct (domain, code) pairs plus one overflow slot, the recent-event ring
//    holds `recentCapacity` records, and the histograms have fixed buckets.
//  * A line carries identifiers, counts and limits only: no tokens, headers, bodies or paths.

/// Which listener a connection arrived on.
public enum ControlSocketTransport: String, Sendable, CaseIterable {
  case tcp
  case unix
}

/// What failed, as an operator would sort it.
public enum ControlSocketFailureKind: String, Sendable, CaseIterable {
  /// A client-side connect to a Unix socket failed (ENOENT, ECONNREFUSED, EMFILE...).
  case unixConnectFailure = "unix-connect-failure"
  /// The admission limits refused the connection or request.
  case admissionRejection = "admission-rejection"
  /// A header, body or output deadline expired.
  case requestTimeout = "request-timeout"
  /// The peer closed (EOF) with a request or response still open.
  case peerEOF = "peer-eof"
  /// The peer reset the connection (ECONNRESET, EPIPE).
  case peerReset = "peer-reset"
  /// A handler answered with an upstream-failure status, or the upstream itself failed.
  case upstreamHTTPFailure = "upstream-http-failure"
  /// `accept` failed for a reason other than descriptor exhaustion.
  case acceptFailure = "accept-failure"
  /// EMFILE / ENFILE: the process or system is out of descriptors.
  case fdExhaustion = "fd-exhaustion"
  /// A listener bind or its ownership claim failed.
  case bootstrapFailure = "bootstrap-failure"
  /// The request was not valid HTTP.
  case malformedRequest = "malformed-request"
  case other
}

/// Where in a connection's life it happened.
public enum ControlSocketPhase: String, Sendable, CaseIterable {
  case bootstrap
  case accept
  case admission
  case connect
  case header
  case body
  case handler
  case output
  case close
}

/// Why admission refused.
public enum ControlSocketRejectionReason: String, Sendable, CaseIterable {
  case serviceConnectionLimit = "service-connection-limit"
  case tokenConnectionLimit = "token-connection-limit"
  case tokenHandlerLimit = "token-handler-limit"
  case globalHandlerLimit = "global-handler-limit"
  case requestTooLarge = "request-too-large"
  /// The listener's admission resolver found no valid key on the request.
  case unauthenticated = "unauthenticated"
}

/// A failure sorted by `ControlSocketTelemetry.attribute`.
public struct ControlSocketAttribution: Equatable, Sendable {
  public var kind: ControlSocketFailureKind
  /// `NSPOSIXErrorDomain`, `NIOCore.IOError`, `ControlSocketTimeout`...
  public var domain: String
  public var code: Int?
  /// The errno the failure carried when it carried one, captured by whoever raised it.
  public var errno: Int32?
  public var rejection: ControlSocketRejectionReason?
}

/// One recorded failure.
public struct ControlSocketTelemetryEvent: Sendable, Equatable {
  public var seq: UInt64
  public var monoMs: Int64
  public var kind: ControlSocketFailureKind
  public var phase: ControlSocketPhase
  public var connectionID: String?
  public var transport: ControlSocketTransport?
  public var generation: UInt64?
  public var errorDomain: String?
  public var errorCode: Int?
  public var errno: Int32?
  public var activeConnections: Int?
  public var activeHandlers: Int?
  public var rejection: ControlSocketRejectionReason?
  public var elapsedMs: Double?
  public var detail: String?
  /// The pid of the process on the other end of an accepted Unix socket, read at accept
  /// (Darwin `LOCAL_PEERPID`, Linux `SO_PEERCRED`). Nil for TCP, and when the kernel no longer
  /// knew the peer. Names the client of a connection that never sent a request.
  public var peerPID: Int32?

  /// `key=value` pairs, fixed order, no free text beyond `detail` (which callers keep to a static
  /// word or a number).
  public var line: String {
    var parts = ["seq=\(seq)", "mono_ms=\(monoMs)", "kind=\(kind.rawValue)", "phase=\(phase.rawValue)"]
    if let connectionID { parts.append("conn=\(connectionID)") }
    if let transport { parts.append("transport=\(transport.rawValue)") }
    if let generation { parts.append("generation=\(generation)") }
    if let peerPID { parts.append("peer_pid=\(peerPID)") }
    if let errorDomain { parts.append("error_domain=\(errorDomain)") }
    if let errorCode { parts.append("error_code=\(errorCode)") }
    if let errno { parts.append("errno=\(errno)") }
    if let activeConnections { parts.append("active_connections=\(activeConnections)") }
    if let activeHandlers { parts.append("active_handlers=\(activeHandlers)") }
    if let rejection { parts.append("rejection=\(rejection.rawValue)") }
    if let elapsedMs { parts.append("elapsed_ms=\(Int(elapsedMs.rounded()))") }
    if let detail { parts.append("detail=\(detail)") }
    return parts.joined(separator: " ")
  }
}

/// Fixed-bucket latency histogram. `counts[i]` holds samples <= `bounds[i]`; the last slot is the
/// overflow.
public struct ControlSocketHistogram: Sendable, Equatable {
  public static let boundsMs: [Double] = [1, 5, 10, 50, 100, 500, 1_000, 5_000, 15_000, 30_000]
  public private(set) var counts = [UInt64](repeating: 0, count: boundsMs.count + 1)
  public private(set) var samples: UInt64 = 0
  public private(set) var sumMs: Double = 0
  public private(set) var maxMs: Double = 0

  public init() {}

  public mutating func add(_ ms: Double) {
    let value = ms.isFinite ? max(0, ms) : 0
    var index = Self.boundsMs.count
    for (i, bound) in Self.boundsMs.enumerated() where value <= bound {
      index = i
      break
    }
    counts[index] += 1
    samples += 1
    sumMs += value
    maxMs = max(maxMs, value)
  }

  /// The smallest bucket bound that covers `fraction` of the samples; nil when empty or when the
  /// quantile falls in the overflow bucket.
  public func quantileBound(_ fraction: Double) -> Double? {
    guard samples > 0 else { return nil }
    let target = UInt64((Double(samples) * fraction).rounded(.up))
    var seen: UInt64 = 0
    for (i, count) in counts.enumerated() {
      seen += count
      if seen >= max(1, target) { return i < Self.boundsMs.count ? Self.boundsMs[i] : nil }
    }
    return nil
  }
}

public enum ControlSocketHistogramKind: String, Sendable, CaseIterable {
  /// Accept to close.
  case connectionLifetime = "connection-lifetime"
  /// Request head to the handler's completion (response finished).
  case handlerElapsed = "handler-elapsed"
  /// A host-local connect probe.
  case connectProbe = "connect-probe"
}

/// The guest bridge's own connection count (`<marker>total=N/256 control=A proxy=B`, where the
/// host names the marker: the bridge's log prefix is the host's, not the plugin's).
public struct ControlSocketBridgeCounts: Sendable, Equatable {
  public var total: Int
  public var cap: Int
  public var control: Int
  public var proxy: Int

  /// Parses the bridge's `<marker>total=T/C control=A proxy=B` line; nil for any other line, or an
  /// empty `marker`. The host injects `marker` (the bridge's "active" log prefix).
  public static func parse(_ line: String, marker: String) -> ControlSocketBridgeCounts? {
    guard !marker.isEmpty, let range = line.range(of: marker) else { return nil }
    var total: Int?
    var cap: Int?
    var control: Int?
    var proxy: Int?
    for field in line[range.upperBound...].split(whereSeparator: { $0 == " " || $0 == "\n" }) {
      let pair = field.split(separator: "=", maxSplits: 1)
      guard pair.count == 2 else { continue }
      switch pair[0] {
      case "total":
        let parts = pair[1].split(separator: "/")
        total = parts.first.flatMap { Int($0) }
        if parts.count == 2 { cap = Int(parts[1]) }
      case "control": control = Int(pair[1])
      case "proxy": proxy = Int(pair[1])
      default: break
      }
    }
    guard let total, let cap, total >= 0, cap > 0 else { return nil }
    return ControlSocketBridgeCounts(
      total: total, cap: cap, control: control ?? 0, proxy: proxy ?? 0)
  }
}

public struct ControlSocketTelemetrySnapshot: Sendable, Equatable {
  public var monoMs: Int64
  public var accepted: UInt64
  public var closed: UInt64
  /// Keep-alive connections the header-idle deadline reaped between requests. Not failures.
  public var idleKeepAliveClosed: UInt64
  public var activeConnections: Int
  public var peakActiveConnections: Int
  public var activeHandlers: Int
  public var peakActiveHandlers: Int
  public var failures: [ControlSocketFailureKind: UInt64]
  public var failuresByPhase: [String: UInt64]
  public var rejections: [ControlSocketRejectionReason: UInt64]
  /// "domain:code" to count; at most `errorCodeCapacity` keys plus "other:overflow".
  public var errorCodes: [String: UInt64]
  public var histograms: [ControlSocketHistogramKind: ControlSocketHistogram]
  public var bridge: ControlSocketBridgeCounts?
  public var bridgePeakTotal: Int
  public var bridgeAgeMs: Int64?
  public var droppedEvents: UInt64
  public var recent: [ControlSocketTelemetryEvent]
  public var totalFailures: UInt64 { failures.values.reduce(0, +) }

  /// One summary line.
  public var line: String {
    let fail = ControlSocketFailureKind.allCases.compactMap { kind -> String? in
      guard let n = failures[kind], n > 0 else { return nil }
      return "\(kind.rawValue)=\(n)"
    }.joined(separator: ",")
    var text =
      "mono_ms=\(monoMs) accepted=\(accepted) closed=\(closed) active=\(activeConnections) "
      + "peak_active=\(peakActiveConnections) handlers=\(activeHandlers) "
      + "peak_handlers=\(peakActiveHandlers) failures=[\(fail)]"
    if idleKeepAliveClosed > 0 { text += " idle_keepalive_closed=\(idleKeepAliveClosed)" }
    if let bridge {
      text += " bridge=\(bridge.total)/\(bridge.cap) bridge_peak=\(bridgePeakTotal)"
    }
    if droppedEvents > 0 { text += " dropped_events=\(droppedEvents)" }
    return text
  }
}

public final class ControlSocketTelemetry: @unchecked Sendable {
  public static let errorCodeCapacity = 32
  public static let recentCapacity = 64

  private let lock = NSLock()
  private let nowNanos: @Sendable () -> UInt64
  private let log: LifecycleLog?
  private let sink: (@Sendable (ControlSocketTelemetryEvent) -> Void)?

  private var seq: UInt64 = 0
  private var accepted: UInt64 = 0
  private var closed: UInt64 = 0
  private var idleKeepAliveClosed: UInt64 = 0
  private var active = 0
  private var peakActive = 0
  private var handlers = 0
  private var peakHandlers = 0
  private var failures: [ControlSocketFailureKind: UInt64] = [:]
  private var byPhase: [String: UInt64] = [:]
  private var rejections: [ControlSocketRejectionReason: UInt64] = [:]
  private var errorCodes: [String: UInt64] = [:]
  private var histograms: [ControlSocketHistogramKind: ControlSocketHistogram] = [:]
  private var recent: [ControlSocketTelemetryEvent] = []
  private var dropped: UInt64 = 0
  private var bridge: ControlSocketBridgeCounts?
  private var bridgeAt: UInt64 = 0
  private var bridgePeak = 0

  /// - Parameters:
  ///   - log: where each failure line goes (rate limited per site by the log); nil keeps the
  ///     telemetry silent, counters only.
  ///   - sink: receives every event (before rate limiting); tests use it.
  ///   - nowNanos: monotonic clock; tests drive it.
  public init(
    log: LifecycleLog?,
    sink: (@Sendable (ControlSocketTelemetryEvent) -> Void)? = nil,
    nowNanos: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
  ) {
    self.log = log
    self.sink = sink
    self.nowNanos = nowNanos
  }

  /// The default-logging form: failure lines go to the module's control-socket log. A separate
  /// initializer because a public default argument can't reference the internal log.
  public convenience init(
    sink: (@Sendable (ControlSocketTelemetryEvent) -> Void)? = nil,
    nowNanos: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
  ) {
    self.init(log: controlSocketLog, sink: sink, nowNanos: nowNanos)
  }

  /// Monotonic nanoseconds, for measuring `elapsed` with the same clock the events use.
  public func now() -> UInt64 { nowNanos() }

  public func elapsedMs(since start: UInt64) -> Double {
    let end = nowNanos()
    return end >= start ? Double(end - start) / 1_000_000 : 0
  }

  // MARK: Gauges and histograms

  public func connectionOpened(active: Int) {
    lock.withLock {
      accepted += 1
      self.active = active
      peakActive = max(peakActive, active)
    }
  }

  public func connectionClosed(active: Int, lifetimeMs: Double?) {
    lock.withLock {
      closed += 1
      self.active = active
      if let lifetimeMs { histograms[.connectionLifetime, default: .init()].add(lifetimeMs) }
    }
  }

  /// A connection that had already carried a request sat idle past the header deadline and was
  /// closed by the server. That is a keep-alive reap, the server's normal housekeeping, so it
  /// counts here and is never a failure (no `failures`, no `recent` entry, no log line).
  public func noteIdleKeepAliveClose() {
    lock.withLock { idleKeepAliveClosed += 1 }
  }

  public func handlerStarted(active: Int) {
    lock.withLock {
      handlers = active
      peakHandlers = max(peakHandlers, active)
    }
  }

  public func handlerFinished(active: Int, elapsedMs: Double) {
    lock.withLock {
      handlers = active
      histograms[.handlerElapsed, default: .init()].add(elapsedMs)
    }
  }

  public func observe(_ kind: ControlSocketHistogramKind, ms: Double) {
    lock.withLock { histograms[kind, default: .init()].add(ms) }
  }

  public func noteBridge(_ counts: ControlSocketBridgeCounts) {
    let at = nowNanos()
    lock.withLock {
      bridge = counts
      bridgeAt = at
      bridgePeak = max(bridgePeak, counts.total)
    }
  }

  // MARK: Failures

  /// Records a failure whose cause the caller already knows.
  @discardableResult
  public func record(
    kind: ControlSocketFailureKind,
    phase: ControlSocketPhase,
    connectionID: String? = nil,
    transport: ControlSocketTransport? = nil,
    generation: UInt64? = nil,
    errorDomain: String? = nil,
    errorCode: Int? = nil,
    errno: Int32? = nil,
    activeConnections: Int? = nil,
    activeHandlers: Int? = nil,
    rejection: ControlSocketRejectionReason? = nil,
    elapsedMs: Double? = nil,
    detail: String? = nil,
    peerPID: Int32? = nil
  ) -> ControlSocketTelemetryEvent {
    let mono = Int64(nowNanos() / 1_000_000)
    let event = lock.withLock { () -> ControlSocketTelemetryEvent in
      seq += 1
      failures[kind, default: 0] += 1
      byPhase["\(kind.rawValue)@\(phase.rawValue)", default: 0] += 1
      if let rejection { rejections[rejection, default: 0] += 1 }
      if let errorDomain {
        let key = "\(errorDomain):\(errorCode.map(String.init) ?? "-")"
        if errorCodes[key] != nil || errorCodes.count < Self.errorCodeCapacity {
          errorCodes[key, default: 0] += 1
        } else {
          errorCodes["other:overflow", default: 0] += 1
        }
      }
      let event = ControlSocketTelemetryEvent(
        seq: seq, monoMs: mono, kind: kind, phase: phase, connectionID: connectionID,
        transport: transport, generation: generation, errorDomain: errorDomain,
        errorCode: errorCode, errno: errno, activeConnections: activeConnections,
        activeHandlers: activeHandlers, rejection: rejection, elapsedMs: elapsedMs, detail: detail,
        peerPID: peerPID)
      recent.append(event)
      if recent.count > Self.recentCapacity {
        recent.removeFirst(recent.count - Self.recentCapacity)
        dropped += 1
      }
      return event
    }
    sink?(event)
    log?.notice(site: "telemetry-\(kind.rawValue)", event.line)
    return event
  }

  /// Sorts `error` and records it.
  @discardableResult
  public func record(
    error: Error,
    phase: ControlSocketPhase,
    connectionID: String? = nil,
    transport: ControlSocketTransport? = nil,
    generation: UInt64? = nil,
    activeConnections: Int? = nil,
    activeHandlers: Int? = nil,
    elapsedMs: Double? = nil,
    peerPID: Int32? = nil
  ) -> ControlSocketTelemetryEvent {
    let attribution = Self.attribute(error, phase: phase)
    return record(
      kind: attribution.kind, phase: phase, connectionID: connectionID, transport: transport,
      generation: generation, errorDomain: attribution.domain, errorCode: attribution.code,
      errno: attribution.errno, activeConnections: activeConnections,
      activeHandlers: activeHandlers, rejection: attribution.rejection, elapsedMs: elapsedMs,
      peerPID: peerPID)
  }

  public func snapshot() -> ControlSocketTelemetrySnapshot {
    let at = nowNanos()
    return lock.withLock {
      ControlSocketTelemetrySnapshot(
        monoMs: Int64(at / 1_000_000), accepted: accepted, closed: closed,
        idleKeepAliveClosed: idleKeepAliveClosed, activeConnections: active, peakActiveConnections: peakActive, activeHandlers: handlers,
        peakActiveHandlers: peakHandlers, failures: failures, failuresByPhase: byPhase,
        rejections: rejections, errorCodes: errorCodes, histograms: histograms, bridge: bridge,
        bridgePeakTotal: bridgePeak,
        bridgeAgeMs: bridge == nil ? nil : Int64((at &- bridgeAt) / 1_000_000),
        droppedEvents: dropped, recent: recent)
    }
  }

  // MARK: Attribution

  /// Whether `code` means the process or system ran out of descriptors.
  static func isDescriptorExhaustion(_ code: Int32) -> Bool { code == EMFILE || code == ENFILE }

  /// The HTTP decoder's report that the channel closed with a message half-parsed. That is the
  /// close (the peer's, or ours after a deadline), not a malformed request; the connection's close
  /// path records the close, so the server skips this error rather than counting it twice.
  public static func isTruncatedByClose(_ error: Error) -> Bool {
    guard let parser = error as? HTTPParserError else { return false }
    return parser == .invalidEOFState
  }

  /// Sorts an error by what it says and where it happened. The errno comes from the error itself
  /// (NIO's `IOError` records it at the failing syscall); this never reads the thread's `errno`,
  /// which a later call may have overwritten.
  public static func attribute(_ error: Error, phase: ControlSocketPhase) -> ControlSocketAttribution
  {
    if error is ControlSocketTimeout {
      return .init(
        kind: .requestTimeout, domain: "ControlSocketTimeout", code: nil, errno: nil,
        rejection: nil)
    }
    if let server = error as? ControlSocketServerError {
      switch server {
      case .requestTooLarge:
        return .init(
          kind: .admissionRejection, domain: "ControlSocketServerError", code: nil, errno: nil,
          rejection: .requestTooLarge)
      case .connectionClosed:
        return .init(
          kind: .peerEOF, domain: "ControlSocketServerError", code: nil, errno: nil, rejection: nil)
      default:
        return .init(
          kind: .other, domain: "ControlSocketServerError", code: nil, errno: nil, rejection: nil)
      }
    }
    if let owner = error as? ControlSocketOwnershipError {
      var code: Int32?
      if case .uncertain(_, let value) = owner { code = value }
      return .init(
        kind: .bootstrapFailure, domain: "ControlSocketOwnershipError", code: code.map(Int.init),
        errno: code, rejection: nil)
    }
    if let io = error as? IOError {
      return fromErrno(io.errnoCode, domain: "NIOCore.IOError", phase: phase)
    }
    if let channel = error as? ChannelError {
      switch channel {
      case .eof, .alreadyClosed, .ioOnClosedChannel, .outputClosed, .inputClosed:
        return .init(
          kind: .peerEOF, domain: "NIOCore.ChannelError", code: nil, errno: nil, rejection: nil)
      case .connectTimeout:
        return .init(
          kind: phase == .connect ? .unixConnectFailure : .requestTimeout,
          domain: "NIOCore.ChannelError", code: nil, errno: ETIMEDOUT, rejection: nil)
      default:
        return .init(
          kind: .other, domain: "NIOCore.ChannelError", code: nil, errno: nil, rejection: nil)
      }
    }
    if isTruncatedByClose(error) {
      return .init(
        kind: .peerEOF, domain: "NIOHTTP1.HTTPParserError", code: nil, errno: nil, rejection: nil)
    }
    if error is HTTPParserError {
      return .init(
        kind: .malformedRequest, domain: "NIOHTTP1.HTTPParserError", code: nil, errno: nil,
        rejection: nil)
    }
    let ns = error as NSError
    if ns.domain == NSPOSIXErrorDomain {
      return fromErrno(Int32(truncatingIfNeeded: ns.code), domain: NSPOSIXErrorDomain, phase: phase)
    }
    return .init(kind: .other, domain: ns.domain, code: ns.code, errno: nil, rejection: nil)
  }

  public static func fromErrno(_ code: Int32, domain: String, phase: ControlSocketPhase)
    -> ControlSocketAttribution
  {
    let kind: ControlSocketFailureKind
    switch code {
    case EMFILE, ENFILE:
      // Descriptor exhaustion reads the same wherever it lands, but on the client side of a connect
      // it is still a failed connect: keep the phase, name the cause.
      kind = phase == .connect ? .unixConnectFailure : .fdExhaustion
    case ECONNRESET, EPIPE:
      kind = .peerReset
    case ETIMEDOUT:
      kind = phase == .connect ? .unixConnectFailure : .requestTimeout
    case ECONNREFUSED, ENOENT, EACCES, EAGAIN:
      kind =
        phase == .connect
        ? .unixConnectFailure : (phase == .bootstrap ? .bootstrapFailure : .other)
    case EADDRINUSE, EADDRNOTAVAIL, ENAMETOOLONG:
      kind = .bootstrapFailure
    case ECONNABORTED, ENOBUFS, ENOMEM:
      kind = phase == .accept ? .acceptFailure : .other
    default:
      kind = phase == .accept ? .acceptFailure : (phase == .connect ? .unixConnectFailure : .other)
    }
    return .init(kind: kind, domain: domain, code: Int(code), errno: code, rejection: nil)
  }

  /// A handler's response status that names an upstream failure.
  public static func isUpstreamFailureStatus(_ status: Int) -> Bool {
    status == 502 || status == 503 || status == 504 || status == 529
  }
}

// MARK: - Host-local connect probe

#if !os(Windows)
  /// One non-blocking connect to a Unix socket, with the errno captured the instant the syscall
  /// returned and the time it took. Closes its descriptor. Never sends a byte, so it adds one
  /// accepted-then-closed connection to the listener's counters and nothing else.
  public enum ControlSocketUnixConnectProbe {
    public struct Result: Sendable, Equatable {
      public var connected: Bool
      public var errno: Int32?
      public var timedOut: Bool
      public var elapsedMs: Double

      public var attribution: ControlSocketAttribution? {
        if connected { return nil }
        if timedOut {
          return .init(
            kind: .unixConnectFailure, domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT),
            errno: ETIMEDOUT, rejection: nil)
        }
        return errno.map {
          ControlSocketTelemetry.fromErrno($0, domain: NSPOSIXErrorDomain, phase: .connect)
        }
      }
    }

    public static func run(path: String, timeoutMs: Int32 = 1_000) -> Result {
      let started = DispatchTime.now().uptimeNanoseconds
      func elapsed() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000
      }
      #if canImport(Glibc) || canImport(Musl)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      #endif
      // errno is read on the line after the failing call, before anything else runs.
      guard fd >= 0 else {
        let code = errno
        return Result(connected: false, errno: code, timedOut: false, elapsedMs: elapsed())
      }
      defer { _ = close(fd) }
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        return Result(
          connected: false, errno: ENAMETOOLONG, timedOut: false, elapsedMs: elapsed())
      }
      withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in bytes.enumerated() { raw[index] = byte }
        raw[bytes.count] = 0
      }
      let rc = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      let connectErrno = errno
      if rc == 0 { return Result(connected: true, errno: nil, timedOut: false, elapsedMs: elapsed()) }
      guard connectErrno == EINPROGRESS || connectErrno == EAGAIN else {
        return Result(
          connected: false, errno: connectErrno, timedOut: false, elapsedMs: elapsed())
      }
      var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
      let ready = poll(&descriptor, 1, timeoutMs)
      let pollErrno = errno
      if ready == 0 {
        return Result(connected: false, errno: nil, timedOut: true, elapsedMs: elapsed())
      }
      if ready < 0 {
        return Result(connected: false, errno: pollErrno, timedOut: false, elapsedMs: elapsed())
      }
      var soError: Int32 = 0
      var length = socklen_t(MemoryLayout<Int32>.size)
      let got = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
      let sockErrno = errno
      if got != 0 {
        return Result(connected: false, errno: sockErrno, timedOut: false, elapsedMs: elapsed())
      }
      return Result(
        connected: soError == 0, errno: soError == 0 ? nil : soError, timedOut: false,
        elapsedMs: elapsed())
    }
  }
#endif
