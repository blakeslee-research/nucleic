import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Shared, bounded HTTP/1.1 transport for host control services.
///
/// `ControlSocketServer` owns TCP listeners on every supported platform and Unix-domain listeners
/// on POSIX hosts. All instances share one dedicated two-thread SwiftNIO event-loop group. NIO
/// handlers do HTTP framing, admission bookkeeping, deadline timers, and channel backpressure only;
/// `handler` always runs in an unstructured Swift task outside an event loop.
///
/// A request exposes a streaming ``ControlSocketRequestBody``. Consumers may iterate chunks with
/// `next()` (the token proxy should do this) or call `collect()` (appropriate for MCP). Exactly one
/// body read may be pending. ``ControlSocketResponseWriter`` preserves HTTP pipeline order, supports
/// streaming response bodies, applies the configured output watermarks, and provides event-loop
/// timer based SSE keepalives through `scheduleKeepalives`. Producers suspend while the channel is
/// above its high watermark and resume below the low watermark; keepalives are suppressed rather
/// than queued while output is high. The token proxy can supply its 32 MiB body limit and 4 MiB / 1
/// MiB output watermarks in a policy without changing the transport.
///
/// The server enforces service, bearer-token, handler, request, pipeline, output, and idle limits.
/// `cancel(token:)` synchronously releases that token's admission reservations and cancels exactly
/// its handler tasks. Ordinary HTTP handlers may still write their cancellation response. A
/// streaming handler opts into immediate channel teardown with
/// ``ControlSocketResponseWriter/closeImmediatelyOnTokenCancellation()``; that path does not wait
/// for buffered output to flush.
public final class ControlSocketServer: @unchecked Sendable {
  public typealias Handler = @Sendable (ControlSocketRequest, ControlSocketResponseWriter) async -> Void
  public typealias PressureHandler = @Sendable () -> Void

  static let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(System.coreCount, 4)))

  /// The label of a listener whose owner names none.
  public static let defaultLabel = "control-socket"

  public let policy: ControlSocketLimitPolicy
  /// Names this listener's service in refusal bodies and log lines ("model-proxy", "approval").
  public let label: String
  /// Decides each request's admission key, or refuses it, before any per-key count is taken; nil
  /// keys admission on the bearer token.
  private let admissionResolver: ControlSocketAdmissionResolver?
  private let handler: Handler
  private let pressureHandler: PressureHandler?
  private let admission: ControlSocketAdmission
  /// Pressure evidence (A2): counters, histograms and attributed failures. Observation only.
  public let telemetry: ControlSocketTelemetry
  private let lock = NSLock()
  private var tcpChannel: Channel?
  private var tcpGeneration: UInt64 = 0
  private var tcpBindAttempt: ControlSocketBindAttempt?
  private var unixChannel: Channel?
  private var unixPath: String?
  private var unixGeneration: UInt64 = 0
  private var unixBindAttempt: ControlSocketBindAttempt?
  #if !os(Windows)
    /// The installed Unix listener's path lock and bound-socket identity.
    private var unixClaim: ControlSocketUnixClaim?
  #endif
  /// Unix stops still finishing: a closing channel, or a bind that lands after its stop.
  private var unixDrains: [UUID: Task<Void, Never>] = [:]

  public init(
    policy: ControlSocketLimitPolicy = .approval,
    onPressure: PressureHandler? = nil,
    telemetry: ControlSocketTelemetry = ControlSocketTelemetry(),
    label: String = ControlSocketServer.defaultLabel,
    handler: @escaping Handler,
    admissionResolver: ControlSocketAdmissionResolver? = nil
  ) {
    self.policy = policy
    self.label = label
    self.admissionResolver = admissionResolver
    self.telemetry = telemetry
    self.handler = handler
    self.pressureHandler = onPressure
    self.admission = ControlSocketAdmission(policy: policy)
  }

  public var isTCPListening: Bool {
    lock.withLock { tcpChannel?.isActive == true }
  }

  /// Listening means an open channel bound at `path` whose socket is still the file at `path`
  /// (same device and inode), not merely that some file exists there.
  public func isUnixListening(at path: String) -> Bool {
    lock.withLock { () -> Bool in
      #if os(Windows)
        return unixChannel?.isActive == true && unixPath == path
          && FileManager.default.fileExists(atPath: path)
      #else
        return unixChannel?.isActive == true && unixPath == path && unixClaimOwnsPathLocked()
      #endif
    }
  }

  /// The installed Unix listener, with the identity it bound and what is at its path now; nil when
  /// none is installed.
  public func unixListenerState() -> ControlSocketUnixListenerState? {
    #if os(Windows)
      return nil
    #else
      return lock.withLock {
        guard let path = unixPath else { return nil }
        return ControlSocketUnixListenerState(
          path: path, generation: unixGeneration, isActive: unixChannel?.isActive == true,
          boundIdentity: unixClaim?.boundIdentity,
          pathIdentity: ControlSocketUnixClaim.identity(atPath: path))
      }
    #endif
  }

  /// Waits until every stopped Unix listener has closed and released its path, including a bind
  /// that was still in flight when it was stopped. A replacement listener at the same path starts
  /// only after this, so no old owner's cleanup can race it.
  public func unixListenerStopped() async {
    while true {
      let pending = lock.withLock { Array(unixDrains.values) }
      if pending.isEmpty { return }
      for drain in pending { await drain.value }
    }
  }

  #if !os(Windows)
    /// Caller holds `lock`.
    private func unixClaimOwnsPathLocked() -> Bool {
      guard let path = unixPath, let bound = unixClaim?.boundIdentity else { return false }
      return ControlSocketUnixClaim.identity(atPath: path) == bound
    }
  #endif

  public func startTCP(host: String, port: Int = 0) async throws -> UInt16 {
    let callGeneration = lock.withLock { tcpGeneration }
    while true {
      guard callGeneration == lock.withLock({ tcpGeneration }) else {
        throw ControlSocketServerError.startCancelled
      }
      let attempt: ControlSocketBindAttempt = lock.withLock {
        if let existing = tcpChannel, existing.isActive {
          return ControlSocketBindAttempt(
            generation: tcpGeneration, task: Task { existing })
        }
        if let existing = tcpBindAttempt { return existing }
        let task = Task { try await self.makeBootstrap().bind(host: host, port: port).get() }
        let created = ControlSocketBindAttempt(generation: tcpGeneration, task: task)
        tcpBindAttempt = created
        return created
      }

      let channel: Channel
      do {
        channel = try await attempt.task.value
      } catch {
        let shouldRetry = lock.withLock { () -> Bool in
          if tcpBindAttempt?.id == attempt.id { tcpBindAttempt = nil }
          return callGeneration == tcpGeneration && attempt.generation != tcpGeneration
        }
        if shouldRetry { continue }
        if callGeneration != lock.withLock({ tcpGeneration }) {
          throw ControlSocketServerError.startCancelled
        }
        controlSocketLog.notice(
          site: "tcp-bind-failed",
          "control socket tcp bind failed on \(host):\(port): \(describeSocketError(error))")
        telemetry.record(
          error: error, phase: .bootstrap, transport: .tcp,
          generation: lock.withLock { tcpGeneration }, activeConnections: admission.connectionCount)
        throw error
      }

      enum Result {
        case installed(UInt16)
        case retry
        case cancelled
      }
      let result: Result = lock.withLock {
        if tcpChannel === channel, channel.isActive, let boundPort = channel.localAddress?.port {
          return .installed(UInt16(boundPort))
        }
        guard tcpBindAttempt?.id == attempt.id else {
          return callGeneration == tcpGeneration ? .retry : .cancelled
        }
        guard attempt.generation == tcpGeneration, callGeneration == tcpGeneration else {
          tcpBindAttempt = nil
          channel.close(promise: nil)
          return callGeneration == tcpGeneration ? .retry : .cancelled
        }
        guard let boundPort = channel.localAddress?.port else {
          tcpBindAttempt = nil
          channel.close(promise: nil)
          return .cancelled
        }
        tcpBindAttempt = nil
        tcpChannel = channel
        controlSocketLog.notice(
          site: "tcp-open",
          "control socket tcp listener open on port \(boundPort), generation \(tcpGeneration), "
            + "admission limit \(policy.serviceConnections)")
        return .installed(UInt16(boundPort))
      }
      switch result {
      case .installed(let boundPort): return boundPort
      case .retry: continue
      case .cancelled:
        if channel.localAddress?.port == nil {
          throw ControlSocketServerError.missingBoundPort
        }
        throw ControlSocketServerError.startCancelled
      }
    }
  }

  #if !os(Windows)
    public func startUnix(path: String) async throws -> String {
      if lock.withLock({ unixChannel != nil && (unixPath != path || !unixClaimOwnsPathLocked()) }) {
        stopUnix()
      }
      // A replacement waits for the previous listener's close and cleanup (including a bind that
      // lands after its stop), so it never binds while an old owner can still unlink the path.
      await unixListenerStopped()
      var callGeneration = lock.withLock { unixGeneration }
      while true {
        guard callGeneration == lock.withLock({ unixGeneration }) else {
          throw ControlSocketServerError.startCancelled
        }
        let attempt: ControlSocketBindAttempt = lock.withLock {
          if let existing = unixChannel, existing.isActive {
            return ControlSocketBindAttempt(
              generation: unixGeneration, path: unixPath, task: Task { existing })
          }
          if let existing = unixBindAttempt { return existing }
          let claim = ControlSocketUnixClaimSlot()
          let task = Task {
            let fm = FileManager.default
            try? fm.createDirectory(
              atPath: (path as NSString).deletingLastPathComponent,
              withIntermediateDirectories: true)
            // Ownership before the bind: the path lock excludes every cooperating listener, in this
            // process or another, and a socket file left at the path is unlinked only once a
            // connect proves nothing answers it. Anything uncertain refuses the bind.
            let owned = try ControlSocketUnixClaim.acquire(path: path)
            claim.store(owned)
            do {
              try owned.clearStaleSocket()
              // NIO adopts a socket this claim bound: a server channel NIO binds by path unlinks
              // whatever socket is at that path when it closes, which could be a replacement's.
              let descriptor = try owned.bindListeningSocket(
                backlog: Int32(clamping: self.policy.serviceConnections))
              return try await self.makeBootstrap().withBoundSocket(descriptor).get()
            } catch {
              claim.relinquish()
              throw error
            }
          }
          let created = ControlSocketBindAttempt(
            generation: unixGeneration, path: path, task: task, claim: claim)
          unixBindAttempt = created
          return created
        }

        let channel: Channel
        do {
          channel = try await attempt.task.value
        } catch {
          let shouldRetry = lock.withLock { () -> Bool in
            if unixBindAttempt?.id == attempt.id { unixBindAttempt = nil }
            return callGeneration == unixGeneration
              && (attempt.generation != unixGeneration || attempt.path != path)
          }
          if shouldRetry { continue }
          if callGeneration != lock.withLock({ unixGeneration }) {
            throw ControlSocketServerError.startCancelled
          }
          controlSocketLog.notice(
            site: "unix-bind-failed",
            "control socket unix bind failed at \(path): \(describeSocketError(error))")
          telemetry.record(
            error: error, phase: .bootstrap, transport: .unix,
            generation: lock.withLock { unixGeneration },
            activeConnections: admission.connectionCount)
          throw error
        }

        enum Result {
          case installed
          case rebind
          case retry
          case cancelled
        }
        let result: Result = lock.withLock {
          if unixChannel === channel, channel.isActive {
            return unixPath == path ? .installed : .rebind
          }
          guard unixBindAttempt?.id == attempt.id else {
            return callGeneration == unixGeneration ? .retry : .cancelled
          }
          guard attempt.generation == unixGeneration, callGeneration == unixGeneration else {
            unixBindAttempt = nil
            channel.close(promise: nil)
            // A stale bind gives its path back only if the socket there is still the one it bound.
            let cleanup = attempt.claim?.relinquish()
            controlSocketLog.notice(
              site: "unix-stale-bind",
              "control socket unix bind at \(attempt.path ?? path) landed after its stop: "
                + "generation \(attempt.generation) of \(unixGeneration), cleanup "
                + "\(cleanup.map(String.init(describing:)) ?? "none")")
            return callGeneration == unixGeneration ? .retry : .cancelled
          }
          unixBindAttempt = nil
          unixChannel = channel
          unixPath = attempt.path
          unixClaim = attempt.claim?.take()
          controlSocketLog.notice(
            site: "unix-open",
            "control socket unix listener open at \(attempt.path ?? path), generation "
              + "\(unixGeneration), admission limit \(policy.serviceConnections), socket "
              + "\(unixClaim?.boundIdentity.map(String.init(describing:)) ?? "unknown")")
          return attempt.path == path ? .installed : .rebind
        }
        switch result {
        case .installed: return path
        case .rebind:
          stopUnix()
          callGeneration = lock.withLock { unixGeneration }
        case .retry: continue
        case .cancelled: throw ControlSocketServerError.startCancelled
        }
      }
    }
  #endif

  public func stopTCP() {
    let stopped = lock.withLock { () -> (Channel?, Task<Channel, Error>?) in
      tcpGeneration &+= 1
      defer { tcpChannel = nil }
      return (tcpChannel, tcpBindAttempt?.task)
    }
    stopped.1?.cancel()
    stopped.0?.close(promise: nil)
    if stopped.0 != nil {
      controlSocketLog.notice(
        site: "tcp-close",
        "control socket tcp listener closed, generation \(lock.withLock { tcpGeneration }), "
          + "\(admission.connectionCount) connections open")
    }
  }

  /// Close the Unix listener and give its path back. The socket file is unlinked only while it is
  /// still the one this listener bound (same device and inode, checked and unlinked under the path
  /// lock), so a replacement bound there in the meantime survives. A bind still in flight finishes
  /// in the background and is closed and cleaned up the same way; ``unixListenerStopped()`` waits
  /// for that.
  public func stopUnix() {
    #if os(Windows)
      let stopped = lock.withLock { () -> (Channel?, String?, ControlSocketBindAttempt?) in
        unixGeneration &+= 1
        defer {
          unixChannel = nil
          unixPath = nil
        }
        return (unixChannel, unixPath, unixBindAttempt)
      }
      let cleanup: String? = nil
    #else
      let stopped = lock.withLock {
        () -> (Channel?, String?, ControlSocketBindAttempt?, ControlSocketUnixClaim?) in
        unixGeneration &+= 1
        defer {
          unixChannel = nil
          unixPath = nil
          unixClaim = nil
        }
        return (unixChannel, unixPath, unixBindAttempt, unixClaim)
      }
      let outcome = stopped.3?.relinquish()
      let cleanup = outcome?.description
      if case .replaced(let found)? = outcome {
        controlSocketLog.notice(
          site: "unix-cleanup-refused",
          "control socket unix cleanup at \(stopped.1 ?? "?") left the path alone: it holds "
            + "\(found), not the bound "
            + "\(stopped.3?.boundIdentity.map(String.init(describing:)) ?? "socket")")
      }
    #endif
    let channel = stopped.0
    let pending = stopped.2
    pending?.task.cancel()
    channel?.close(promise: nil)
    if channel != nil || pending != nil {
      lock.withLock {
        let id = UUID()
        unixDrains[id] = Task {
          if let channel { try? await channel.closeFuture.get() }
          if let pending, let late = try? await pending.task.value, late !== channel {
            // Never installed: its generation ended with this stop.
            late.close(promise: nil)
            try? await late.closeFuture.get()
            #if !os(Windows)
              pending.claim?.relinquish()
            #endif
          }
          self.lock.withLock {
            if let pending, self.unixBindAttempt?.id == pending.id { self.unixBindAttempt = nil }
            self.unixDrains.removeValue(forKey: id)
          }
        }
      }
    }
    if channel != nil {
      controlSocketLog.notice(
        site: "unix-close",
        "control socket unix listener closed at \(stopped.1 ?? "?"), generation "
          + "\(lock.withLock { unixGeneration }), \(admission.connectionCount) connections open, "
          + "cleanup \(cleanup ?? "none")"
          + (pending == nil ? "" : ", a bind still in flight"))
    }
  }

  public func stop() {
    stopTCP()
    stopUnix()
    admission.stopAll()
  }

  public func cancel(token: String) {
    admission.cancel(token: token)
  }

  /// Close every open connection and cancel its handlers, leaving the listening socket(s) up.
  package func closeConnections() {
    admission.stopAll()
  }

  // Internal acceptance-test observations; production admission still flows only through sockets.
  var debugConnectionCount: Int { admission.connectionCount }
  func debugConnectionCount(token: String) -> Int { admission.connectionCount(token: token) }

  /// Which listener an accepted channel came from and that listener's current generation, read when
  /// the connection arrives (the bootstrap is built before the generation is known to the accept).
  private func listenerContext(isUnix: Bool) -> (ControlSocketTransport, UInt64) {
    lock.withLock { isUnix ? (.unix, unixGeneration) : (.tcp, tcpGeneration) }
  }

  private static func isUnixListener(_ address: SocketAddress?) -> Bool {
    if case .unixDomainSocket? = address { return true }
    return false
  }

  private func makeBootstrap() -> ServerBootstrap {
    ServerBootstrap(group: Self.eventLoopGroup)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .serverChannelOption(ChannelOptions.backlog, value: Int32(policy.serviceConnections))
      // Pass-through: only notes an accept failure (EMFILE, ENFILE, ECONNABORTED…) with its errno.
      .serverChannelInitializer { [telemetry, admission] channel in
        let isUnix = Self.isUnixListener(channel.localAddress)
        return channel.pipeline.addHandler(
          ControlSocketAcceptErrorLogger(
            telemetry: telemetry,
            context: { [weak self] in
              self?.listenerContext(isUnix: isUnix) ?? (isUnix ? .unix : .tcp, 0)
            },
            active: { admission.connectionCount }))
      }
      .childChannelOption(
        ChannelOptions.writeBufferWaterMark,
        value: ChannelOptions.Types.WriteBufferWaterMark(
          low: policy.outputLowWatermark, high: policy.outputHighWatermark)
      )
      .childChannelOption(ChannelOptions.autoRead, value: true)
      .childChannelInitializer {
        [weak self, admission, handler, policy, pressureHandler, telemetry, label, admissionResolver]
        channel in
        let (transport, generation) =
          self?.listenerContext(
            isUnix: Self.isUnixListener(channel.parent?.localAddress ?? channel.localAddress))
          ?? (.tcp, 0)
        guard let connectionID = admission.adopt(channel: channel) else {
          controlSocketLog.notice(
            site: "accept-overflow",
            "control socket connection refused with 503: \(admission.connectionCount) open at the "
              + "admission limit of \(policy.serviceConnections)")
          telemetry.record(
            kind: .admissionRejection, phase: .accept, transport: transport,
            generation: generation, activeConnections: admission.connectionCount,
            activeHandlers: admission.handlerCount, rejection: .serviceConnectionLimit,
            detail: "limit_\(policy.serviceConnections)")
          return channel.pipeline.addHandler(ControlSocketOverflowHandler())
        }
        controlSocketLog.notice(
          site: "accept",
          "control socket connection accepted: \(admission.connectionCount) open of "
            + "\(policy.serviceConnections)")
        telemetry.connectionOpened(active: admission.connectionCount)
        let state = ControlSocketChannelState(channel: channel, policy: policy)
        let httpHandler = ControlSocketHTTPHandler(
          connectionID: connectionID,
          admission: admission,
          state: state,
          policy: policy,
          pressureHandler: pressureHandler,
          handler: handler,
          telemetry: telemetry,
          transport: transport,
          generation: generation,
          label: label,
          admissionResolver: admissionResolver)
        var decoderLimits = NIOHTTPDecoderLimitConfiguration()
        decoderLimits.maxHeaderFieldSize = policy.maximumHeaderBytes
        decoderLimits.maxHeaderListSize = policy.maximumHeaderBytes
        return channel.pipeline.configureHTTPServerPipeline(
          withPipeliningAssistance: false,
          withErrorHandling: true,
          withDecoderLimitConfiguration: decoderLimits
        )
        .flatMap { channel.pipeline.addHandler(httpHandler) }
      }
  }
}

/// What an admission resolver decides about one request.
public enum ControlSocketAdmissionDecision: Sendable {
  /// The admission key to count against, for both the per-listener connection count and the
  /// process-wide handler count. Never a secret: it can reach logs and telemetry.
  case key(String)
  /// No per-key caps (a health route, say); counted as key "". The service and global caps apply.
  case exempt
  /// Refused before any handler runs, with this status. `detail` is a short word (`unknown`,
  /// `absent`) for the log line, never header content.
  case refuse(status: Int, reason: ControlSocketRejectionReason, detail: String)
}

/// Decides a request's admission from its method, path and headers, on the connection's event loop
/// and before any per-key count is taken. The header names are lower-cased (the handler's own
/// dictionary, with the last value of a repeated header). Must be quick and must not block.
public typealias ControlSocketAdmissionResolver =
  @Sendable (_ method: String, _ path: String, _ headers: [String: String]) ->
  ControlSocketAdmissionDecision

public struct ControlSocketLimitPolicy: Sendable {
  public var serviceConnections: Int
  public var tokenConnections: Int
  public var tokenHandlers: Int
  public var globalHandlers: Int
  public var pipelinedRequests: Int
  public var maximumHeaderBytes: Int
  public var maximumRequestBytes: Int
  public var outputHighWatermark: Int
  public var outputLowWatermark: Int
  public var headerIdleTimeout: TimeAmount
  public var bodyIdleTimeout: TimeAmount
  public var outputIdleTimeout: TimeAmount
  public var requestTooLargeResponse: ControlSocketRejectionResponse

  public init(
    serviceConnections: Int,
    tokenConnections: Int,
    tokenHandlers: Int,
    globalHandlers: Int,
    pipelinedRequests: Int,
    maximumHeaderBytes: Int,
    maximumRequestBytes: Int,
    outputHighWatermark: Int,
    outputLowWatermark: Int,
    headerIdleTimeout: TimeAmount,
    bodyIdleTimeout: TimeAmount,
    outputIdleTimeout: TimeAmount,
    requestTooLargeResponse: ControlSocketRejectionResponse
  ) {
    self.serviceConnections = serviceConnections
    self.tokenConnections = tokenConnections
    self.tokenHandlers = tokenHandlers
    self.globalHandlers = globalHandlers
    self.pipelinedRequests = pipelinedRequests
    self.maximumHeaderBytes = maximumHeaderBytes
    self.maximumRequestBytes = maximumRequestBytes
    self.outputHighWatermark = outputHighWatermark
    self.outputLowWatermark = outputLowWatermark
    self.headerIdleTimeout = headerIdleTimeout
    self.bodyIdleTimeout = bodyIdleTimeout
    self.outputIdleTimeout = outputIdleTimeout
    self.requestTooLargeResponse = requestTooLargeResponse
  }

  public static let approval = ControlSocketLimitPolicy(
    serviceConnections: 128,
    tokenConnections: 8,
    tokenHandlers: 16,
    globalHandlers: 256,
    pipelinedRequests: 8,
    maximumHeaderBytes: 4 * 1024 * 1024,
    maximumRequestBytes: 4 * 1024 * 1024,
    outputHighWatermark: 1024 * 1024,
    outputLowWatermark: 512 * 1024,
    headerIdleTimeout: .seconds(15),
    bodyIdleTimeout: .seconds(30),
    outputIdleTimeout: .seconds(30),
    requestTooLargeResponse: .plainRequestTooLarge)
}

public struct ControlSocketRejectionResponse: Sendable {
  public let status: Int
  public let reason: String
  public let contentType: String?
  public let body: Data

  public init(status: Int, reason: String, contentType: String?, body: Data) {
    self.status = status
    self.reason = reason
    self.contentType = contentType
    self.body = body
  }

  public static let plainRequestTooLarge = ControlSocketRejectionResponse(
    status: 413,
    reason: "Payload Too Large",
    contentType: "text/plain; charset=utf-8",
    body: Data("Request body too large.".utf8))
}

public enum ControlSocketTimeout: Error, Equatable, Sendable {
  case headerIdle
  case bodyIdle
  case outputIdle
}

public enum ControlSocketServerError: Error, Sendable {
  case missingBoundPort
  case startCancelled
  case bodyAlreadyBeingRead
  case requestTooLarge
  case connectionClosed
}

private final class ControlSocketBindAttempt: @unchecked Sendable {
  let id = UUID()
  let generation: UInt64
  let path: String?
  let task: Task<Channel, Error>
  /// A Unix bind's path claim, once its task has taken it.
  let claim: ControlSocketUnixClaimSlot?

  init(
    generation: UInt64, path: String? = nil, task: Task<Channel, Error>,
    claim: ControlSocketUnixClaimSlot? = nil
  ) {
    self.generation = generation
    self.path = path
    self.task = task
    self.claim = claim
  }
}

/// The device and inode of a file, as `stat` reports them, with its status-change time in
/// nanoseconds: a filesystem may hand a freed inode number straight to the next file created, so
/// the time tells a replacement apart from the file that was unlinked.
public struct ControlSocketFileIdentity: Hashable, Sendable, CustomStringConvertible {
  public let device: UInt64
  public let inode: UInt64
  public let changeTime: Int64

  public init(device: UInt64, inode: UInt64, changeTime: Int64 = 0) {
    self.device = device
    self.inode = inode
    self.changeTime = changeTime
  }

  public var description: String { "dev \(device) ino \(inode)" }
}

/// An installed Unix listener as its owner can verify it: the socket it bound and what is at its
/// path now.
public struct ControlSocketUnixListenerState: Sendable, Equatable {
  public let path: String
  /// The server's Unix generation (bumped by every stop).
  public let generation: UInt64
  public let isActive: Bool
  /// Recorded right after the bind.
  public let boundIdentity: ControlSocketFileIdentity?
  /// At the path now; nil when nothing is there.
  public let pathIdentity: ControlSocketFileIdentity?

  /// The file at the path is still the socket this listener bound.
  public var ownsPath: Bool { boundIdentity != nil && boundIdentity == pathIdentity }
}

/// Why a Unix bind refused a path it could not prove it may own.
public enum ControlSocketOwnershipError: Error, Equatable, Sendable, CustomStringConvertible {
  /// Another listener, in this process or another, holds the path's lock.
  case heldElsewhere(path: String)
  /// Something that does not take the lock answers connections at the path.
  case liveListener(path: String)
  /// The path holds something other than a socket.
  case pathOccupied(path: String)
  /// The bound socket's identity could not be read.
  case identityUnavailable(path: String)
  /// A syscall failed in a way that leaves ownership unknown.
  case uncertain(path: String, errno: Int32)

  public var description: String {
    switch self {
    case .heldElsewhere(let path): "another listener holds the lock for \(path)"
    case .liveListener(let path): "a listener outside the lock answers at \(path)"
    case .pathOccupied(let path): "\(path) is not a socket"
    case .identityUnavailable(let path): "the socket bound at \(path) has no readable identity"
    case .uncertain(let path, let code): "ownership of \(path) is uncertain: errno=\(code)"
    }
  }
}

/// Holds a Unix bind's claim from the moment its task takes it, so whichever of the waiter, the
/// stop's drain or the bind's own failure path gets there first releases it exactly once.
final class ControlSocketUnixClaimSlot: @unchecked Sendable {
  #if !os(Windows)
    private let lock = NSLock()
    private var claim: ControlSocketUnixClaim?

    func store(_ claim: ControlSocketUnixClaim) { lock.withLock { self.claim = claim } }

    func take() -> ControlSocketUnixClaim? {
      lock.withLock {
        defer { claim = nil }
        return claim
      }
    }

    @discardableResult
    func relinquish() -> ControlSocketUnixClaim.Cleanup? { take()?.relinquish() }
  #endif
}

#if !os(Windows)
  /// A Unix listener's claim on its path: an exclusive `flock` on `<path>.lock`, held from before
  /// the bind until after the cleanup, plus the bound socket's device and inode. Two cooperating
  /// listeners (in this process or another) never hold one path at once, and the cleanup unlinks
  /// the socket only while the file at the path is still the one this claim bound, deciding and
  /// unlinking while the lock is still held. The lock file is unlinked on release too; an acquirer
  /// re-checks that the file it locked is still the one at the path, which makes that safe.
  final class ControlSocketUnixClaim: @unchecked Sendable {
    enum Cleanup: Equatable, Sendable, CustomStringConvertible {
      /// The bound socket was unlinked.
      case unlinked
      /// Nothing was at the path.
      case absent
      /// Another file is at the path now; it was left alone.
      case replaced(ControlSocketFileIdentity)
      /// The claim never bound a socket.
      case unbound
      case alreadyReleased

      var description: String {
        switch self {
        case .unlinked: "unlinked"
        case .absent: "absent"
        case .replaced(let identity): "refused (path holds \(identity))"
        case .unbound: "nothing bound"
        case .alreadyReleased: "already released"
        }
      }
    }

    let path: String
    let lockPath: String
    private let lock = NSLock()
    private let descriptor: Int32
    private let lockIdentity: ControlSocketFileIdentity
    private var bound: ControlSocketFileIdentity?
    private var released = false

    private init(
      path: String, lockPath: String, descriptor: Int32, lockIdentity: ControlSocketFileIdentity
    ) {
      self.path = path
      self.lockPath = lockPath
      self.descriptor = descriptor
      self.lockIdentity = lockIdentity
    }

    var boundIdentity: ControlSocketFileIdentity? { lock.withLock { bound } }

    /// Take `path`'s lock without waiting; throws when another listener holds it.
    static func acquire(path: String) throws -> ControlSocketUnixClaim {
      let lockPath = path + ".lock"
      for _ in 0..<8 {
        let descriptor = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
          throw ControlSocketOwnershipError.uncertain(path: path, errno: errno)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
          let code = errno
          close(descriptor)
          if code == EWOULDBLOCK { throw ControlSocketOwnershipError.heldElsewhere(path: path) }
          throw ControlSocketOwnershipError.uncertain(path: path, errno: code)
        }
        // A previous owner unlinks the lock file on release; a lock on an unlinked file excludes
        // no one, so it counts only while it is still the file at the path.
        var info = stat()
        if fstat(descriptor, &info) == 0, let current = identity(atPath: lockPath),
          current == ControlSocketFileIdentity(info)
        {
          return ControlSocketUnixClaim(
            path: path, lockPath: lockPath, descriptor: descriptor, lockIdentity: current)
        }
        close(descriptor)
      }
      throw ControlSocketOwnershipError.uncertain(path: path, errno: EAGAIN)
    }

    /// Clear what a dead listener left at the path. A socket nothing answers is unlinked; a socket
    /// that answers, or anything that is not a socket, refuses the bind.
    func clearStaleSocket() throws {
      var info = stat()
      guard lstat(path, &info) == 0 else {
        let code = errno
        if code == ENOENT { return }
        throw ControlSocketOwnershipError.uncertain(path: path, errno: code)
      }
      guard (info.st_mode & S_IFMT) == S_IFSOCK else {
        throw ControlSocketOwnershipError.pathOccupied(path: path)
      }
      switch Self.probe(path) {
      case .answered:
        throw ControlSocketOwnershipError.liveListener(path: path)
      case .refused:
        if unlink(path) != 0, errno != ENOENT {
          throw ControlSocketOwnershipError.uncertain(path: path, errno: errno)
        }
      case .unknown(let code):
        throw ControlSocketOwnershipError.uncertain(path: path, errno: code)
      }
    }

    /// Bind and listen a stream socket at the path (mode 0600) and record its identity. The caller
    /// hands the descriptor to NIO (`withBoundSocket`), whose channel then never unlinks the path
    /// on close: the path's cleanup is ``relinquish()``'s alone.
    func bindListeningSocket(backlog: Int32) throws -> Int32 {
      #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      #endif
      guard fd >= 0 else { throw Self.posixError(errno) }
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
      let result = Self.withAddress(path) { address, length in bind(fd, address, length) }
      guard result == 0 else {
        let code = result == nil ? ENAMETOOLONG : errno
        _ = close(fd)
        throw Self.posixError(code)
      }
      _ = chmod(path, 0o600)
      guard listen(fd, backlog) == 0 else {
        let code = errno
        _ = close(fd)
        throw Self.posixError(code)
      }
      do {
        try recordBinding()
      } catch {
        _ = close(fd)
        throw error
      }
      return fd
    }

    /// Record the identity of the socket just bound at the path.
    @discardableResult
    func recordBinding() throws -> ControlSocketFileIdentity {
      guard let identity = Self.identity(atPath: path) else {
        throw ControlSocketOwnershipError.identityUnavailable(path: path)
      }
      lock.withLock { bound = identity }
      return identity
    }

    private static func posixError(_ code: Int32) -> NSError {
      NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// Calls `body` with `path` as a `sockaddr_un`; nil when the path does not fit.
    private static func withAddress<T>(
      _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) -> T? {
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
      withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in bytes.enumerated() { raw[index] = byte }
        raw[bytes.count] = 0
      }
      return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
    }

    /// Unlink the socket if the path still holds the one this claim bound, then drop the lock.
    /// Idempotent.
    @discardableResult
    func relinquish() -> Cleanup {
      lock.withLock {
        guard !released else { return .alreadyReleased }
        released = true
        defer {
          if Self.identity(atPath: lockPath) == lockIdentity { _ = unlink(lockPath) }
          _ = close(descriptor)
        }
        guard let bound else { return .unbound }
        guard let current = Self.identity(atPath: path) else { return .absent }
        guard current == bound else { return .replaced(current) }
        return unlink(path) == 0 ? .unlinked : .absent
      }
    }

    /// The identity of the file at `path` itself (a symlink is not followed); nil when absent.
    static func identity(atPath path: String) -> ControlSocketFileIdentity? {
      var info = stat()
      guard lstat(path, &info) == 0 else { return nil }
      return ControlSocketFileIdentity(info)
    }

    private enum Probe {
      case answered
      case refused
      case unknown(Int32)
    }

    /// Whether a listener answers at `path`, without blocking: a full backlog still counts as an
    /// answer on Linux. (Darwin reports a full backlog as a refusal; the lock is what keeps a
    /// cooperating listener's path from reaching this point.)
    private static func probe(_ path: String) -> Probe {
      #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
      #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      #endif
      guard fd >= 0 else { return .unknown(errno) }
      defer { _ = close(fd) }
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
      guard let result = withAddress(path, { address, length in connect(fd, address, length) })
      else { return .unknown(ENAMETOOLONG) }
      if result == 0 { return .answered }
      let code = errno
      switch code {
      case EINPROGRESS, EAGAIN: return .answered
      case ECONNREFUSED, ENOENT: return .refused
      default: return .unknown(code)
      }
    }
  }

  extension ControlSocketFileIdentity {
    init(_ info: stat) {
      #if canImport(Darwin)
        let changed = info.st_ctimespec
      #else
        let changed = info.st_ctim
      #endif
      self.init(
        device: UInt64(truncatingIfNeeded: info.st_dev),
        inode: UInt64(truncatingIfNeeded: info.st_ino),
        changeTime: Int64(changed.tv_sec) &* 1_000_000_000 &+ Int64(changed.tv_nsec))
    }
  }
#endif

public struct ControlSocketRequest: Sendable {
  public let method: String
  public let path: String
  public let headers: [String: String]
  public let body: ControlSocketRequestBody

  public var bearerToken: String {
    let authorization = headers["authorization"] ?? ""
    return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
  }

  public var requestsConnectionClose: Bool {
    headers["connection"]?.lowercased() == "close"
  }
}

public final class ControlSocketRequestBody: @unchecked Sendable {
  private let maximumBytes: Int
  private let lock = NSLock()
  private var chunks: [Data] = []
  private var receivedBytes = 0
  private var terminal: Result<Void, Error>?
  private var waiter: CheckedContinuation<Data?, Error>?

  init(maximumBytes: Int) {
    self.maximumBytes = maximumBytes
  }

  public func next() async throws -> Data? {
    try await withCheckedThrowingContinuation { continuation in
      lock.lock()
      if !chunks.isEmpty {
        let chunk = chunks.removeFirst()
        lock.unlock()
        continuation.resume(returning: chunk)
      } else if let terminal {
        lock.unlock()
        switch terminal {
        case .success: continuation.resume(returning: nil)
        case .failure(let error): continuation.resume(throwing: error)
        }
      } else if waiter != nil {
        lock.unlock()
        continuation.resume(throwing: ControlSocketServerError.bodyAlreadyBeingRead)
      } else {
        waiter = continuation
        lock.unlock()
      }
    }
  }

  public func collect() async throws -> Data {
    var result = Data()
    while let chunk = try await next() { result.append(chunk) }
    return result
  }

  fileprivate func offer(_ data: Data) -> Bool {
    lock.lock()
    guard terminal == nil else {
      lock.unlock()
      return false
    }
    receivedBytes += data.count
    guard receivedBytes <= maximumBytes else {
      let continuation = waiter
      waiter = nil
      terminal = .failure(ControlSocketServerError.requestTooLarge)
      lock.unlock()
      continuation?.resume(throwing: ControlSocketServerError.requestTooLarge)
      return false
    }
    if let continuation = waiter {
      waiter = nil
      lock.unlock()
      continuation.resume(returning: data)
    } else {
      chunks.append(data)
      lock.unlock()
    }
    return true
  }

  fileprivate func finish(_ error: Error? = nil) {
    lock.lock()
    guard terminal == nil else {
      lock.unlock()
      return
    }
    let continuation = waiter
    waiter = nil
    terminal = error.map(Result.failure) ?? .success(())
    lock.unlock()
    if let error {
      continuation?.resume(throwing: error)
    } else {
      continuation?.resume(returning: nil)
    }
  }
}

public final class ControlSocketKeepalive: @unchecked Sendable {
  private let lock = NSLock()
  private var task: RepeatedTask?

  fileprivate init(_ task: RepeatedTask) { self.task = task }

  public func cancel() {
    let task = lock.withLock { () -> RepeatedTask? in
      defer { self.task = nil }
      return self.task
    }
    task?.cancel()
  }

  deinit { cancel() }
}

public final class ControlSocketResponseWriter: @unchecked Sendable {
  private let channel: Channel
  private let state: ControlSocketChannelState
  private let predecessor: EventLoopFuture<Void>
  private let completion: EventLoopPromise<Void>
  private let lock = NSLock()
  private var predecessorPassed = false
  private var finished = false
  private var keepaliveEmissions = 0
  private var closeImmediatelyWhenTokenCancelled = false
  private var tokenCancellationRequested = false

  fileprivate init(
    channel: Channel,
    state: ControlSocketChannelState,
    predecessor: EventLoopFuture<Void>,
    completion: EventLoopPromise<Void>
  ) {
    self.channel = channel
    self.state = state
    self.predecessor = predecessor
    self.completion = completion
  }

  public func writeHead(
    status: Int,
    reason: String,
    headers: [(String, String)]
  ) async throws {
    try await waitForTurn()
    state.noteResponse(status: status)
    var nioHeaders = HTTPHeaders()
    for (name, value) in headers { nioHeaders.add(name: name, value: value) }
    let head = HTTPResponseHead(
      version: .http1_1,
      status: HTTPResponseStatus(statusCode: status, reasonPhrase: reason),
      headers: nioHeaders)
    try await channel.writeAndFlush(HTTPServerResponsePart.head(head)).get()
  }

  public func writeBody(_ data: Data) async throws {
    try await waitForTurn()
    let chunkSize = max(1, state.policy.outputHighWatermark - state.policy.outputLowWatermark)
    var offset = 0
    while offset < data.count {
      try await state.waitUntilWritable()
      let end = min(data.count, offset + chunkSize)
      var buffer = channel.allocator.buffer(capacity: end - offset)
      buffer.writeBytes(data[offset..<end])
      try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer))).get()
      offset = end
    }
  }

  public func writeKeepaliveIfWritable(_ data: Data) {
    channel.eventLoop.execute { [channel, state] in
      guard state.canEmitKeepalive else { return }
      // Nothing may follow the terminating chunk: `finish` sets `finished` before it enqueues the
      // end, and a keep-alive connection carries the client's next response right after it. The
      // check and the write are one step on the event loop, so the end cannot slip in between.
      guard !self.lock.withLock({ self.finished }) else { return }
      self.lock.withLock { self.keepaliveEmissions += 1 }
      var buffer = channel.allocator.buffer(capacity: data.count)
      buffer.writeBytes(data)
      channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
    }
  }

  public func scheduleKeepalives(every interval: TimeAmount, bytes: Data) -> ControlSocketKeepalive {
    let repeated = channel.eventLoop.scheduleRepeatedTask(
      initialDelay: interval, delay: interval
    ) { [weak self] _ in
      self?.writeKeepaliveIfWritable(bytes)
    }
    return ControlSocketKeepalive(repeated)
  }

  /// Marks a streaming response for immediate channel teardown if its bearer token is cancelled.
  /// Normal request/response handlers intentionally do not opt in: cancellation may be part of
  /// their response contract, so they retain an opportunity to flush that response first.
  public func closeImmediatelyOnTokenCancellation() {
    let shouldClose = lock.withLock { () -> Bool in
      closeImmediatelyWhenTokenCancelled = true
      return tokenCancellationRequested
    }
    if shouldClose {
      state.markServerClose()
      channel.close(promise: nil)
    }
  }

  public func finish(close: Bool = false) async {
    let shouldFinish = lock.withLock { () -> Bool in
      guard !finished else { return false }
      finished = true
      return true
    }
    guard shouldFinish else { return }
    do {
      try await waitForTurn()
      try await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
      completion.succeed(())
      if close {
        state.markServerClose()
        channel.close(promise: nil)
      }
    } catch {
      completion.fail(error)
      channel.close(promise: nil)
    }
  }

  fileprivate func finishIfNeeded() async {
    await finish()
  }

  var debugKeepaliveEmissions: Int { lock.withLock { keepaliveEmissions } }
  var debugIsOutputWritable: Bool { state.canEmitKeepalive }

  fileprivate func tokenWasCancelled() {
    let shouldClose = lock.withLock { () -> Bool in
      tokenCancellationRequested = true
      return closeImmediatelyWhenTokenCancelled
    }
    if shouldClose {
      state.markServerClose()
      channel.close(promise: nil)
    }
  }

  private func waitForTurn() async throws {
    let needsWait = lock.withLock { !predecessorPassed }
    guard needsWait else { return }
    try await predecessor.get()
    lock.withLock { predecessorPassed = true }
  }
}

private final class ControlSocketOverflowHandler: ChannelDuplexHandler, @unchecked Sendable {
  typealias InboundIn = ByteBuffer
  typealias OutboundIn = ByteBuffer
  typealias OutboundOut = ByteBuffer

  func channelActive(context: ChannelHandlerContext) {
    var buffer = context.channel.allocator.buffer(capacity: 128)
    buffer.writeString(
      "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\nRetry-After: 1\r\n\r\n"
    )
    let channel = context.channel
    context.writeAndFlush(wrapOutboundOut(buffer)).whenComplete { _ in
      channel.close(promise: nil)
    }
  }
}

private final class ControlSocketChannelState: @unchecked Sendable {
  let channel: Channel
  let policy: ControlSocketLimitPolicy
  private let lock = NSLock()
  private var writableWaiters: [EventLoopPromise<Void>] = []
  private var outputTimeout: Scheduled<Void>?
  private var telemetry: ControlSocketTelemetry?
  private var connectionID: String?
  private var transport: ControlSocketTransport?
  private var generation: UInt64?
  private var admission: ControlSocketAdmission?
  private var serverClosed = false

  /// The response side is closing the channel on purpose, so the close that follows is not the
  /// peer's.
  func markServerClose() { lock.withLock { serverClosed = true } }
  var isServerClose: Bool { lock.withLock { serverClosed } }

  init(channel: Channel, policy: ControlSocketLimitPolicy) {
    self.channel = channel
    self.policy = policy
  }

  /// Gives the response side what it needs to attribute an output deadline or an upstream-failure
  /// status to this connection. Telemetry only.
  func attach(
    telemetry: ControlSocketTelemetry, connectionID: String, transport: ControlSocketTransport,
    generation: UInt64, admission: ControlSocketAdmission
  ) {
    lock.withLock {
      self.telemetry = telemetry
      self.connectionID = connectionID
      self.transport = transport
      self.generation = generation
      self.admission = admission
    }
  }

  /// A handler wrote a response head: a 502/503/504/529 is counted as an upstream HTTP failure.
  func noteResponse(status: Int) {
    guard ControlSocketTelemetry.isUpstreamFailureStatus(status) else { return }
    let context = lock.withLock { (telemetry, connectionID, transport, generation, admission) }
    context.0?.record(
      kind: .upstreamHTTPFailure, phase: .handler, connectionID: context.1,
      transport: context.2, generation: context.3, activeConnections: context.4?.connectionCount,
      activeHandlers: context.4?.handlerCount, detail: "status_\(status)")
  }

  func noteOutputTimeout() {
    let context = lock.withLock { (telemetry, connectionID, transport, generation, admission) }
    context.0?.record(
      kind: .requestTimeout, phase: .output, connectionID: context.1, transport: context.2,
      generation: context.3, errorDomain: "ControlSocketTimeout",
      activeConnections: context.4?.connectionCount, activeHandlers: context.4?.handlerCount,
      detail: "output_idle")
  }

  var canEmitKeepalive: Bool { channel.isActive && channel.isWritable }

  func waitUntilWritable() async throws {
    if channel.isWritable { return }
    let promise = channel.eventLoop.makePromise(of: Void.self)
    lock.withLock {
      writableWaiters.append(promise)
      if outputTimeout == nil {
        outputTimeout = channel.eventLoop.scheduleTask(in: policy.outputIdleTimeout) {
          self.noteOutputTimeout()
          self.failOutputWaiters(ControlSocketTimeout.outputIdle)
          self.channel.close(promise: nil)
        }
      }
    }
    try await promise.futureResult.get()
  }

  func becameWritable() {
    guard channel.isWritable else { return }
    let waiters = lock.withLock { () -> [EventLoopPromise<Void>] in
      let result = writableWaiters
      writableWaiters.removeAll()
      outputTimeout?.cancel()
      outputTimeout = nil
      return result
    }
    for waiter in waiters { waiter.succeed(()) }
  }

  func failOutputWaiters(_ error: Error) {
    let waiters = lock.withLock { () -> [EventLoopPromise<Void>] in
      let result = writableWaiters
      writableWaiters.removeAll()
      outputTimeout?.cancel()
      outputTimeout = nil
      return result
    }
    for waiter in waiters { waiter.fail(error) }
  }
}

private enum ControlSocketHandlerAdmission {
  case admitted(UUID)
  case tokenLimited
  case globallyLimited
}

/// Process-wide handler admission shared by every control service. Connection and pipeline limits
/// remain service-local; the expensive business-handler budget is genuinely global.
private final class ControlSocketProcessHandlerAdmission: @unchecked Sendable {
  static let shared = ControlSocketProcessHandlerAdmission()
  private let lock = NSLock()
  private var reservations: [UUID: String] = [:]
  private var tokenReservations: [String: Set<UUID>] = [:]

  func reserve(token: String, policy: ControlSocketLimitPolicy) -> ControlSocketHandlerAdmission {
    lock.withLock {
      guard reservations.count < policy.globalHandlers else { return .globallyLimited }
      guard token.isEmpty || tokenReservations[token, default: []].count < policy.tokenHandlers
      else { return .tokenLimited }
      let id = UUID()
      reservations[id] = token
      if !token.isEmpty { tokenReservations[token, default: []].insert(id) }
      return .admitted(id)
    }
  }

  func release(_ id: UUID) {
    lock.withLock {
      guard let token = reservations.removeValue(forKey: id) else { return }
      tokenReservations[token]?.remove(id)
      if tokenReservations[token]?.isEmpty == true { tokenReservations.removeValue(forKey: token) }
    }
  }
}

private final class ControlSocketAdmission: @unchecked Sendable {
  private struct HandlerRecord {
    let task: Task<Void, Never>
    let writer: ControlSocketResponseWriter
  }

  private struct ConnectionRecord {
    let channel: Channel
    var tokens: Set<String> = []
    var tasks: [UUID: HandlerRecord] = [:]
  }

  private let policy: ControlSocketLimitPolicy
  private let lock = NSLock()
  private var connections: [UUID: ConnectionRecord] = [:]
  private var tokenConnections: [String: Set<UUID>] = [:]
  private var reservations: [UUID: (connection: UUID, token: String, process: UUID)] = [:]
  private var tokenReservations: [String: Set<UUID>] = [:]

  init(policy: ControlSocketLimitPolicy) { self.policy = policy }

  var connectionCount: Int { lock.withLock { connections.count } }

  /// Handlers this service has reserved (admitted and not yet released).
  var handlerCount: Int { lock.withLock { reservations.count } }

  func connectionCount(token: String) -> Int {
    lock.withLock { tokenConnections[token]?.count ?? 0 }
  }

  func adopt(channel: Channel) -> UUID? {
    lock.withLock {
      guard connections.count < policy.serviceConnections else { return nil }
      let id = UUID()
      connections[id] = ConnectionRecord(channel: channel)
      return id
    }
  }

  func register(token: String, on connectionID: UUID) -> Bool {
    guard !token.isEmpty else { return true }
    return lock.withLock {
      guard var connection = connections[connectionID] else { return false }
      if connection.tokens.contains(token) { return true }
      var ids = tokenConnections[token, default: []]
      guard ids.count < policy.tokenConnections else { return false }
      ids.insert(connectionID)
      tokenConnections[token] = ids
      connection.tokens.insert(token)
      connections[connectionID] = connection
      return true
    }
  }

  func reserveHandler(token: String, connectionID: UUID) -> ControlSocketHandlerAdmission {
    lock.withLock {
      let processAdmission = ControlSocketProcessHandlerAdmission.shared.reserve(
        token: token, policy: policy)
      guard case .admitted(let processID) = processAdmission else { return processAdmission }
      let id = UUID()
      reservations[id] = (connectionID, token, processID)
      if !token.isEmpty { tokenReservations[token, default: []].insert(id) }
      return .admitted(id)
    }
  }

  func attach(
    task: Task<Void, Never>, writer: ControlSocketResponseWriter,
    reservationID: UUID, connectionID: UUID
  ) {
    lock.withLock {
      guard reservations[reservationID] != nil, var connection = connections[connectionID]
      else {
        task.cancel()
        writer.tokenWasCancelled()
        return
      }
      connection.tasks[reservationID] = HandlerRecord(task: task, writer: writer)
      connections[connectionID] = connection
    }
  }

  func release(reservationID: UUID) {
    lock.withLock {
      guard let reservation = reservations.removeValue(forKey: reservationID) else { return }
      ControlSocketProcessHandlerAdmission.shared.release(reservation.process)
      tokenReservations[reservation.token]?.remove(reservationID)
      if tokenReservations[reservation.token]?.isEmpty == true {
        tokenReservations.removeValue(forKey: reservation.token)
      }
      connections[reservation.connection]?.tasks.removeValue(forKey: reservationID)
    }
  }

  func close(connectionID: UUID) {
    let tasks = lock.withLock { () -> [Task<Void, Never>] in
      guard let connection = connections.removeValue(forKey: connectionID) else { return [] }
      for token in connection.tokens {
        tokenConnections[token]?.remove(connectionID)
        if tokenConnections[token]?.isEmpty == true { tokenConnections.removeValue(forKey: token) }
      }
      for reservationID in connection.tasks.keys { releaseLocked(reservationID) }
      return connection.tasks.values.map(\.task)
    }
    for task in tasks { task.cancel() }
  }

  func cancel(token: String) {
    let handlers = lock.withLock { () -> [HandlerRecord] in
      let connectionIDs = tokenConnections.removeValue(forKey: token) ?? []
      for connectionID in connectionIDs {
        connections[connectionID]?.tokens.remove(token)
      }
      let reservationIDs = tokenReservations.removeValue(forKey: token) ?? []
      var handlers: [HandlerRecord] = []
      for reservationID in reservationIDs {
        guard let reservation = reservations.removeValue(forKey: reservationID) else { continue }
        ControlSocketProcessHandlerAdmission.shared.release(reservation.process)
        if let handler = connections[reservation.connection]?.tasks.removeValue(
          forKey: reservationID)
        {
          handlers.append(handler)
        }
      }
      return handlers
    }
    for handler in handlers {
      handler.task.cancel()
      handler.writer.tokenWasCancelled()
    }
  }

  func stopAll() {
    let result = lock.withLock { () -> ([Task<Void, Never>], [Channel]) in
      let tasks = connections.values.flatMap { $0.tasks.values.map(\.task) }
      let channels = connections.values.map(\.channel)
      for reservation in reservations.values {
        ControlSocketProcessHandlerAdmission.shared.release(reservation.process)
      }
      connections.removeAll()
      tokenConnections.removeAll()
      reservations.removeAll()
      tokenReservations.removeAll()
      return (Array(tasks), channels)
    }
    for task in result.0 { task.cancel() }
    for channel in result.1 { channel.close(promise: nil) }
  }

  private func releaseLocked(_ id: UUID) {
    guard let reservation = reservations.removeValue(forKey: id) else { return }
    ControlSocketProcessHandlerAdmission.shared.release(reservation.process)
    tokenReservations[reservation.token]?.remove(id)
    if tokenReservations[reservation.token]?.isEmpty == true {
      tokenReservations.removeValue(forKey: reservation.token)
    }
  }
}

private final class ControlSocketHTTPHandler: ChannelDuplexHandler, @unchecked Sendable {
  typealias InboundIn = HTTPServerRequestPart
  typealias OutboundIn = HTTPServerResponsePart

  private let connectionID: UUID
  private let admission: ControlSocketAdmission
  private let state: ControlSocketChannelState
  private let policy: ControlSocketLimitPolicy
  private let pressureHandler: ControlSocketServer.PressureHandler?
  private let handler: ControlSocketServer.Handler
  private let telemetry: ControlSocketTelemetry
  private let transport: ControlSocketTransport
  private let generation: UInt64
  /// The owning listener's service label, for refusal bodies and log lines.
  private let label: String
  /// Keys admission in place of the bearer token; nil keeps the bearer token as the key.
  private let admissionResolver: ControlSocketAdmissionResolver?
  private let shortID: String
  private let openedAt: UInt64
  /// Why this handler closed the channel itself (a timeout, a refusal); nil when the peer or the
  /// server's stop closed it. Event-loop confined.
  private var closeCause: ControlSocketFailureKind?
  private var sawBytes = false
  /// The pid on the other end of an accepted Unix socket, read when the connection goes active so
  /// a client that connects and never speaks is still named on its timeout. Event-loop confined.
  private var peerPID: Int32?
  private var currentBody: ControlSocketRequestBody?
  private var currentRejected = false
  private var outstanding = 0
  private var lastResponse: EventLoopFuture<Void>?
  private var idleTimer: Scheduled<Void>?

  init(
    connectionID: UUID,
    admission: ControlSocketAdmission,
    state: ControlSocketChannelState,
    policy: ControlSocketLimitPolicy,
    pressureHandler: ControlSocketServer.PressureHandler?,
    handler: @escaping ControlSocketServer.Handler,
    telemetry: ControlSocketTelemetry,
    transport: ControlSocketTransport,
    generation: UInt64,
    label: String,
    admissionResolver: ControlSocketAdmissionResolver? = nil
  ) {
    self.telemetry = telemetry
    self.transport = transport
    self.generation = generation
    self.label = label
    self.admissionResolver = admissionResolver
    let short = String(connectionID.uuidString.prefix(8))
    self.shortID = short
    self.openedAt = telemetry.now()
    state.attach(
      telemetry: telemetry, connectionID: short, transport: transport,
      generation: generation, admission: admission)
    self.connectionID = connectionID
    self.admission = admission
    self.state = state
    self.policy = policy
    self.pressureHandler = pressureHandler
    self.handler = handler
  }

  func channelActive(context: ChannelHandlerContext) {
    lastResponse = context.eventLoop.makeSucceededFuture(())
    if transport == .unix { peerPID = ControlSocketPeer.pid(of: context.channel) }
    armIdle(.headerIdle, timeout: policy.headerIdleTimeout, channel: context.channel)
    context.fireChannelActive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    switch unwrapInboundIn(data) {
    case .head(let head):
      idleTimer?.cancel()
      let headers = Dictionary(
        head.headers.map { ($0.name.lowercased(), $0.value) },
        uniquingKeysWith: { _, last in last })
      let headerBytes =
        head.method.rawValue.utf8.count + head.uri.utf8.count
        + head.headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
      let declaredBodyBytes = headers["content-length"].flatMap(Int.init) ?? 0
      guard headerBytes <= policy.maximumHeaderBytes,
        headerBytes <= policy.maximumRequestBytes,
        declaredBodyBytes >= 0
      else {
        noteRejection(.requestTooLarge, phase: .header, detail: "header_bytes_\(headerBytes)")
        context.close(promise: nil)
        return
      }
      let predecessor = lastResponse ?? context.eventLoop.makeSucceededFuture(())
      let completion = context.eventLoop.makePromise(of: Void.self)
      lastResponse = completion.futureResult
      let writer = ControlSocketResponseWriter(
        channel: context.channel, state: state,
        predecessor: predecessor, completion: completion)
      guard declaredBodyBytes <= policy.maximumRequestBytes - headerBytes else {
        currentRejected = true
        reject(
          writer: writer,
          response: policy.requestTooLargeResponse,
          retryAfter: false,
          channel: context.channel)
        return
      }
      sawBytes = true
      let token: String
      if let admissionResolver {
        switch admissionResolver(head.method.rawValue, head.uri, headers) {
        case .key(let key):
          token = key
        case .exempt:
          token = ""
        case .refuse(let status, let rejection, let detail):
          currentRejected = true
          reject(
            writer: writer, status: status,
            reason: HTTPResponseStatus(statusCode: status).reasonPhrase,
            retryAfter: rejection != .unauthenticated && (status == 429 || status == 503),
            channel: context.channel, because: rejection, keyDetail: detail)
          return
        }
      } else {
        token = bearerToken(headers)
      }

      guard admission.register(token: token, on: connectionID) else {
        currentRejected = true
        reject(
          writer: writer, status: 429, reason: "Too Many Requests",
          retryAfter: true, channel: context.channel, because: .tokenConnectionLimit)
        return
      }
      switch admission.reserveHandler(token: token, connectionID: connectionID) {
      case .tokenLimited:
        currentRejected = true
        reject(
          writer: writer, status: 429, reason: "Too Many Requests",
          retryAfter: true, channel: context.channel, because: .tokenHandlerLimit)
        return
      case .globallyLimited:
        currentRejected = true
        pressureHandler?()
        reject(
          writer: writer, status: 503, reason: "Service Unavailable",
          retryAfter: true, channel: context.channel, because: .globalHandlerLimit)
        return
      case .admitted(let reservationID):
        let handlerStartedAt = telemetry.now()
        telemetry.handlerStarted(active: admission.handlerCount)
        let body = ControlSocketRequestBody(
          maximumBytes: policy.maximumRequestBytes - headerBytes)
        currentBody = body
        outstanding += 1
        let request = ControlSocketRequest(
          method: head.method.rawValue, path: head.uri, headers: headers, body: body)
        let channel = context.channel
        let task = Task { [handler, admission, owner = self, channel, telemetry] in
          await handler(request, writer)
          await writer.finishIfNeeded()
          admission.release(reservationID: reservationID)
          telemetry.handlerFinished(
            active: admission.handlerCount, elapsedMs: telemetry.elapsedMs(since: handlerStartedAt))
          channel.eventLoop.execute {
            owner.outstanding -= 1
            if owner.outstanding < owner.policy.pipelinedRequests {
              channel.setOption(ChannelOptions.autoRead, value: true).whenSuccess {
                channel.read()
              }
            }
            if owner.outstanding == 0 && owner.currentBody == nil {
              owner.armIdle(
                .headerIdle, timeout: owner.policy.headerIdleTimeout,
                channel: channel)
            }
          }
        }
        admission.attach(
          task: task, writer: writer,
          reservationID: reservationID, connectionID: connectionID)
        armIdle(.bodyIdle, timeout: policy.bodyIdleTimeout, channel: context.channel)
      }

    case .body(var buffer):
      guard !currentRejected else { return }
      idleTimer?.cancel()
      let data = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
      guard currentBody?.offer(data) == true else {
        currentBody?.finish(ControlSocketServerError.requestTooLarge)
        noteRejection(.requestTooLarge, phase: .body, detail: "body_limit")
        context.close(promise: nil)
        return
      }
      armIdle(.bodyIdle, timeout: policy.bodyIdleTimeout, channel: context.channel)

    case .end:
      idleTimer?.cancel()
      if currentRejected {
        currentRejected = false
      } else {
        currentBody?.finish()
        currentBody = nil
        if outstanding >= policy.pipelinedRequests {
          let channel = context.channel
          channel.setOption(ChannelOptions.autoRead, value: false).whenFailure {
            _ in channel.close(promise: nil)
          }
        }
      }
      if outstanding == 0 {
        armIdle(.headerIdle, timeout: policy.headerIdleTimeout, channel: context.channel)
      }
    }
  }

  func channelWritabilityChanged(context: ChannelHandlerContext) {
    state.becameWritable()
    context.fireChannelWritabilityChanged()
  }

  func channelInactive(context: ChannelHandlerContext) {
    idleTimer?.cancel()
    // A close this handler did not cause, with a request or response still open, is the peer's.
    if closeCause == nil && !state.isServerClose && (currentBody != nil || outstanding > 0) {
      telemetry.record(
        kind: .peerEOF, phase: currentBody != nil ? .body : .handler, connectionID: shortID,
        transport: transport, generation: generation, activeConnections: admission.connectionCount,
        activeHandlers: admission.handlerCount,
        elapsedMs: telemetry.elapsedMs(since: openedAt),
        detail: "mid_request", peerPID: peerPID)
    }
    currentBody?.finish(ControlSocketServerError.connectionClosed)
    state.failOutputWaiters(ControlSocketServerError.connectionClosed)
    admission.close(connectionID: connectionID)
    telemetry.connectionClosed(
      active: admission.connectionCount, lifetimeMs: telemetry.elapsedMs(since: openedAt))
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: Error) {
    // The decoder reports a close mid-message as a parse error; `channelInactive` and the deadline
    // timer already record that close, so it is not also a malformed request.
    if !ControlSocketTelemetry.isTruncatedByClose(error) {
      let attribution = ControlSocketTelemetry.attribute(error, phase: .handler)
      if closeCause == nil { closeCause = attribution.kind }
      telemetry.record(
        error: error, phase: currentBody != nil ? .body : .handler, connectionID: shortID,
        transport: transport, generation: generation, activeConnections: admission.connectionCount,
        activeHandlers: admission.handlerCount, elapsedMs: telemetry.elapsedMs(since: openedAt),
        peerPID: peerPID)
    }
    currentBody?.finish(error)
    context.close(promise: nil)
  }

  /// Telemetry for a refusal that does not go through `reject` (the connection is just closed).
  private func noteRejection(
    _ reason: ControlSocketRejectionReason, phase: ControlSocketPhase, detail: String
  ) {
    closeCause = .admissionRejection
    telemetry.record(
      kind: .admissionRejection, phase: phase, connectionID: shortID, transport: transport,
      generation: generation, activeConnections: admission.connectionCount,
      activeHandlers: admission.handlerCount, rejection: reason,
      elapsedMs: telemetry.elapsedMs(since: openedAt), detail: detail, peerPID: peerPID)
  }

  private func reject(
    writer: ControlSocketResponseWriter,
    status: Int,
    reason: String,
    retryAfter: Bool,
    channel: Channel,
    because rejection: ControlSocketRejectionReason,
    keyDetail: String? = nil
  ) {
    let limit = ControlSocketLocalLimit.limit(for: rejection, policy: policy)
    noteRejected(status: status, because: rejection, limit: limit, keyDetail: keyDetail)
    noteRejection(
      rejection, phase: .admission,
      detail: keyDetail.map { "status_\(status)_key_\(ControlSocketLocalLimit.sanitized($0))" }
        ?? "status_\(status)")
    // The local-limit flag makes the app label every retry message on this listener for a minute
    // ("local token-proxy limit"). An unauthenticated refusal is not a limit, and one stray
    // request must not mislabel real upstream errors in every session, so it does not set it.
    if rejection != .unauthenticated {
      ControlSocketLocalRejections.shared.note(label: label)
    }
    // The body says the refusal is this listener's own, so a client that reports it (the agent CLI
    // calls any 429 an API rate limit) does not pass it off as the model provider's.
    let body = ControlSocketLocalLimit.responseBody(
      status: status, rejection: rejection, limit: limit, label: label)
    channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in
      Task {
        var headers = [
          ("Content-Length", String(body.count)),
          ("Content-Type", "application/json"),
          ("Connection", "close"),
        ]
        if retryAfter { headers.append(("Retry-After", "1")) }
        try? await writer.writeHead(status: status, reason: reason, headers: headers)
        if !body.isEmpty { try? await writer.writeBody(body) }
        await writer.finish(close: true)
      }
    }
  }

  private func reject(
    writer: ControlSocketResponseWriter,
    response: ControlSocketRejectionResponse,
    retryAfter: Bool,
    channel: Channel
  ) {
    noteRejected(status: response.status, because: .requestTooLarge, limit: policy.maximumRequestBytes)
    noteRejection(.requestTooLarge, phase: .admission, detail: "status_\(response.status)")
    channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in
      Task {
        var headers = [
          ("Content-Length", String(response.body.count)),
          ("Connection", "close"),
        ]
        if let contentType = response.contentType {
          headers.append(("Content-Type", contentType))
        }
        if retryAfter { headers.append(("Retry-After", "1")) }
        try? await writer.writeHead(
          status: response.status, reason: response.reason, headers: headers)
        if !response.body.isEmpty { try? await writer.writeBody(response.body) }
        await writer.finish(close: true)
      }
    }
  }

  /// One rate-limited line per refused request, with the depth the admission stood at.
  private func noteRejected(
    status: Int, because rejection: ControlSocketRejectionReason, limit: Int,
    keyDetail: String? = nil
  ) {
    controlSocketLog.notice(
      site: "reject-\(status)",
      ControlSocketLocalLimit.logLine(
        status: status, rejection: rejection, limit: limit, label: label,
        connections: admission.connectionCount, policy: policy, keyDetail: keyDetail))
  }

  private func armIdle(
    _ error: ControlSocketTimeout, timeout: TimeAmount, channel: Channel
  ) {
    idleTimer?.cancel()
    idleTimer = channel.eventLoop.scheduleTask(in: timeout) {
      // Idle between requests on a connection that already carried one is a keep-alive reap, not
      // a timeout: counted, never a failure. A connection that never sent a byte, and every body
      // deadline, stay request timeouts.
      if error == .headerIdle && self.sawBytes && self.outstanding == 0 && self.currentBody == nil {
        self.closeCause = .other
        self.telemetry.noteIdleKeepAliveClose()
        channel.close(promise: nil)
        return
      }
      self.closeCause = .requestTimeout
      self.telemetry.record(
        kind: .requestTimeout, phase: error == .headerIdle ? .header : .body,
        connectionID: self.shortID, transport: self.transport, generation: self.generation,
        errorDomain: "ControlSocketTimeout", activeConnections: self.admission.connectionCount,
        activeHandlers: self.admission.handlerCount,
        elapsedMs: self.telemetry.elapsedMs(since: self.openedAt),
        detail: self.sawBytes ? "\(error)" : "\(error)_no_request",
        peerPID: self.peerPID)
      self.currentBody?.finish(error)
      channel.close(promise: nil)
    }
  }

  private func bearerToken(_ headers: [String: String]) -> String {
    let authorization = headers["authorization"] ?? ""
    return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
  }
}

// MARK: - Peer pid

/// The process on the other end of an accepted Unix-domain connection, as the kernel records it:
/// `LOCAL_PEERPID` at `SOL_LOCAL` on Darwin, the `pid` of `SO_PEERCRED` on Linux. Diagnostic only —
/// a pid is recycled and says nothing about authority.
enum ControlSocketPeer {
  #if os(Linux)
    /// `struct ucred`, whose layout the ABI fixes (Glibc does not import it).
    private struct UCred: Sendable {
      var pid: Int32 = 0
      var uid: UInt32 = 0
      var gid: UInt32 = 0
    }
  #endif

  /// The peer's pid, or nil when the channel is not a socket or the kernel no longer knows the
  /// peer. Must run on the channel's event loop, where the read completes inline.
  static func pid(of channel: Channel) -> Int32? {
    guard channel.eventLoop.inEventLoop, let provider = channel as? SocketOptionProvider else {
      return nil
    }
    let found = Found()
    #if os(Linux)
      provider.unsafeGetSocketOption(
        level: NIOBSDSocket.OptionLevel(rawValue: SOL_SOCKET),
        name: NIOBSDSocket.Option(rawValue: SO_PEERCRED)
      ).whenSuccess { (credentials: UCred) in
        found.pid = credentials.pid > 0 ? credentials.pid : nil
      }
    #else
      // <sys/un.h>: SOL_LOCAL = 0, LOCAL_PEERPID = 0x002 (neither is imported as a constant).
      provider.unsafeGetSocketOption(
        level: NIOBSDSocket.OptionLevel(rawValue: 0),
        name: NIOBSDSocket.Option(rawValue: 0x002)
      ).whenSuccess { (pid: Int32) in
        found.pid = pid > 0 ? pid : nil
      }
    #endif
    return found.pid
  }

  /// Written inline on the event loop (the future is already complete there) and read right after.
  private final class Found: @unchecked Sendable { var pid: Int32? }
}

// MARK: - Lifecycle logging

#if canImport(os)
  import os
#endif

/// Rate-limited `.notice` lines for listener lifecycle and admission, public in the unified log
/// (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, A3: the proxy path had no durable logging). Each
/// call names a `site`; a site emits at most `burst` lines per `window` seconds, and the first line
/// of the next window says how many the limit swallowed. Where there is no `os` module (Linux,
/// Windows) the line goes to stderr, like the portable `Logger` shim. Diagnostics only: nothing
/// reads a log line back or branches on one.
public final class LifecycleLog: @unchecked Sendable {
  private struct Window {
    var start: TimeInterval
    var emitted = 0
    var suppressed = 0
  }

  private let category: String
  private let burst: Int
  private let window: TimeInterval
  private let clock: @Sendable () -> TimeInterval
  private let sink: (@Sendable (String) -> Void)?
  private let lock = NSLock()
  private var windows: [String: Window] = [:]

  /// The unified-log subsystem of every line. The host sets it once at startup (a plugin names no
  /// host); until then lines go out under `hydrangea`.
  public static var subsystem: String {
    get { subsystemBox.withLock { $0 } }
    set { subsystemBox.withLock { $0 = newValue } }
  }
  private static let subsystemBox = LifecycleSubsystemBox()

  /// - Parameters:
  ///   - clock: monotonic seconds; tests drive it by hand.
  ///   - sink: replaces the log (tests); receives the finished line.
  public init(
    category: String, burst: Int = 5, window: TimeInterval = 60,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    sink: (@Sendable (String) -> Void)? = nil
  ) {
    self.category = category
    self.burst = max(1, burst)
    self.window = window
    self.clock = clock
    self.sink = sink
  }

  /// Logs `message` at notice level unless `site` has used its burst for this window.
  public func notice(site: String, _ message: @autoclosure () -> String) {
    guard let swallowed = admit(site: site) else { return }
    var line = "[\(site)] \(message())"
    if swallowed > 0 { line += " (+\(swallowed) similar suppressed in the previous \(Int(window))s)" }
    emit(line)
  }

  /// The number of lines `site` swallowed in its previous window when this one may be logged, or
  /// nil when the limit holds it back. Internal so tests can read the decision.
  func admit(site: String) -> Int? {
    let now = clock()
    return lock.withLock {
      var current = windows[site] ?? Window(start: now)
      var swallowed = 0
      if now - current.start >= window {
        swallowed = current.suppressed
        current = Window(start: now)
      }
      guard current.emitted < burst else {
        current.suppressed += 1
        windows[site] = current
        return nil
      }
      current.emitted += 1
      windows[site] = current
      return swallowed
    }
  }

  private func emit(_ line: String) {
    if let sink {
      sink(line)
      return
    }
    #if canImport(os)
      Logger(subsystem: Self.subsystem, category: category).notice("\(line, privacy: .public)")
    #else
      FileHandle.standardError.write(Data("[\(Self.subsystem).\(category)] notice: \(line)\n".utf8))
    #endif
  }
}

private final class LifecycleSubsystemBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value = "hydrangea"

  func withLock<T>(_ body: (inout String) -> T) -> T { lock.withLock { body(&value) } }
}

/// The control sockets' lifecycle and admission lines.
let controlSocketLog = LifecycleLog(category: "control-socket")

/// What a local admission refusal says about itself, in its response body and its log line. A
/// client cannot tell a refusal made here from one made by the service behind this listener (the
/// agent CLI reports every 429 as an API rate limit), so the body names the local limit. Token
/// material never appears: only the label, the limit and the status.
enum ControlSocketLocalLimit {
  /// The configured limit that `rejection` hit.
  static func limit(
    for rejection: ControlSocketRejectionReason, policy: ControlSocketLimitPolicy
  ) -> Int {
    switch rejection {
    case .serviceConnectionLimit: return policy.serviceConnections
    case .tokenConnectionLimit: return policy.tokenConnections
    case .tokenHandlerLimit: return policy.tokenHandlers
    case .globalHandlerLimit: return policy.globalHandlers
    case .requestTooLarge: return policy.maximumRequestBytes
    case .unauthenticated: return 0
    }
  }

  /// A resolver's short detail word as a log line may carry it: ASCII letters, digits, `-` and
  /// `_`, at most 24 of them; `unknown` when nothing remains.
  static func sanitized(_ detail: String) -> String {
    var word = ""
    for scalar in detail.unicodeScalars {
      if word.count >= 24 { break }
      if isLogSafe(scalar) { word.unicodeScalars.append(scalar) }
    }
    return word.isEmpty ? "unknown" : word
  }

  /// One ASCII letter, digit, `-` or `_`, tested in separate steps so the type checker has one
  /// small expression at a time.
  private static func isLogSafe(_ scalar: Unicode.Scalar) -> Bool {
    let value = scalar.value
    if value >= 0x61 && value <= 0x7A { return true }  // a-z
    if value >= 0x41 && value <= 0x5A { return true }  // A-Z
    if value >= 0x30 && value <= 0x39 { return true }  // 0-9
    return value == 0x2D || value == 0x5F  // - _
  }

  /// The sentence a refusal carries, e.g. "Local limit: 64 concurrent requests for this credential
  /// on model-proxy (not the model provider)".
  static func message(
    rejection: ControlSocketRejectionReason, limit: Int, label: String
  ) -> String {
    switch rejection {
    case .tokenConnectionLimit, .tokenHandlerLimit:
      return "Local limit: \(limit) concurrent requests for this credential on \(label) "
        + "(not the model provider)"
    case .unauthenticated:
      return "Local refusal: no valid proxy lease key for this container on \(label) "
        + "(not the model provider)"
    default:
      return "Local limit: \(limit) concurrent requests on \(label) (not the model provider)"
    }
  }

  /// The JSON error body in the shape the model API uses: `{"type":"error","error":{...}}`. A 429 is
  /// a `rate_limit_error`, an unauthenticated refusal a `permission_error`; any other status is an
  /// `api_error`.
  static func responseBody(
    status: Int, rejection: ControlSocketRejectionReason, limit: Int, label: String
  ) -> Data {
    let object: [String: Any] = [
      "type": "error",
      "error": [
        "type": rejection == .unauthenticated
          ? "permission_error" : (status == 429 ? "rate_limit_error" : "api_error"),
        "message": message(rejection: rejection, limit: limit, label: label),
      ],
    ]
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
  }

  /// The `[reject-<status>]` line: which listener refused, which limit it hit, and the depth the
  /// admission stood at.
  static func logLine(
    status: Int, rejection: ControlSocketRejectionReason, limit: Int, label: String,
    connections: Int, policy: ControlSocketLimitPolicy, keyDetail: String? = nil
  ) -> String {
    if rejection == .unauthenticated {
      return "control socket request refused with \(status) by \(label) "
        + "(\(rejection.rawValue), key \(sanitized(keyDetail ?? ""))): \(connections) "
        + "connections open, service limit \(policy.serviceConnections)"
    }
    return "control socket request refused with \(status) by \(label) (\(rejection.rawValue), "
      + "limit \(limit)): \(connections) connections open, service limit "
      + "\(policy.serviceConnections), token limit \(policy.tokenConnections)"
  }
}

/// When each listener last refused a request on one of its own concurrency limits, by listener
/// label. A transcript reads it to tell a local refusal from the model provider's: the agent CLI
/// reports both as an API rate limit. Process-wide, thread-safe, and bounded by the number of
/// distinct listener labels, which the hosts choose.
public final class ControlSocketLocalRejections: @unchecked Sendable {
  public static let shared = ControlSocketLocalRejections()

  private let lock = NSLock()
  private let clock: @Sendable () -> Date
  private var last: [String: Date] = [:]

  /// - Parameter clock: wall-clock time; tests drive it by hand.
  public init(clock: @escaping @Sendable () -> Date = { Date() }) { self.clock = clock }

  public func note(label: String) {
    let now = clock()
    lock.withLock { last[label] = now }
  }

  /// When `label` last refused a request on a local limit; nil if it has not.
  public func lastRejection(label: String) -> Date? {
    lock.withLock { last[label] }
  }

  /// Whether `label` refused a request on a local limit within the last `interval` seconds.
  public func hasRecentRejection(label: String, within interval: TimeInterval) -> Bool {
    guard let at = lastRejection(label: label) else { return false }
    let age = clock().timeIntervalSince(at)
    return age <= interval
  }
}

/// A socket error as `errno=N` when it carries one (NIO's `IOError` does), else its description.
public func describeSocketError(_ error: Error) -> String {
  if let io = error as? IOError { return "errno=\(io.errnoCode) (\(io.description))" }
  let ns = error as NSError
  if ns.domain == NSPOSIXErrorDomain { return "errno=\(ns.code) (\(ns.localizedDescription))" }
  return String(describing: error)
}

/// Sits first in a listener's pipeline and notes an accept failure with its errno before handing
/// it on unchanged, so descriptor exhaustion (EMFILE/ENFILE) shows up in the log instead of as
/// a silently refusing listener.
private final class ControlSocketAcceptErrorLogger: ChannelInboundHandler, @unchecked Sendable {
  typealias InboundIn = Channel

  private let telemetry: ControlSocketTelemetry
  private let context: @Sendable () -> (ControlSocketTransport, UInt64)
  private let active: @Sendable () -> Int

  init(
    telemetry: ControlSocketTelemetry,
    context: @escaping @Sendable () -> (ControlSocketTransport, UInt64),
    active: @escaping @Sendable () -> Int
  ) {
    self.telemetry = telemetry
    self.context = context
    self.active = active
  }

  func errorCaught(context: ChannelHandlerContext, error: Error) {
    if error is NIOFcntlFailedError {
      // Darwin refuses `fcntl` on an accepted socket whose peer already closed (EINVAL), and NIO
      // reports that as an accept error before the channel exists. It is a connection that
      // arrived and was gone by the time it was accepted, not a listener fault: count it as
      // accepted-then-closed (the lifetime is below the accept latency) and record no failure.
      controlSocketLog.notice(
        site: "accept-peer-gone", "control socket connection closed by its peer before accept")
      let open = active()
      telemetry.connectionOpened(active: open)
      telemetry.connectionClosed(active: open, lifetimeMs: 0)
      return
    }
    controlSocketLog.notice(
      site: "accept-error", "control socket accept failed: \(describeSocketError(error))")
    // The errno is the one NIO recorded at the failing accept, carried by the error.
    let (transport, generation) = self.context()
    telemetry.record(
      error: error, phase: .accept, transport: transport, generation: generation,
      activeConnections: active())
    context.fireErrorCaught(error)
  }
}
