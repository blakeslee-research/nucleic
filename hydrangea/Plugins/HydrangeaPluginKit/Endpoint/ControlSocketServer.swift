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

  static let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)

  public let policy: ControlSocketLimitPolicy
  private let handler: Handler
  private let pressureHandler: PressureHandler?
  private let admission: ControlSocketAdmission
  private let lock = NSLock()
  private var tcpChannel: Channel?
  private var tcpGeneration: UInt64 = 0
  private var tcpBindAttempt: ControlSocketBindAttempt?
  private var unixChannel: Channel?
  private var unixPath: String?
  private var unixGeneration: UInt64 = 0
  private var unixBindAttempt: ControlSocketBindAttempt?

  public init(
    policy: ControlSocketLimitPolicy = .approval,
    onPressure: PressureHandler? = nil,
    handler: @escaping Handler
  ) {
    self.policy = policy
    self.handler = handler
    self.pressureHandler = onPressure
    self.admission = ControlSocketAdmission(policy: policy)
  }

  public var isTCPListening: Bool {
    lock.withLock { tcpChannel?.isActive == true }
  }

  public func isUnixListening(at path: String) -> Bool {
    lock.withLock {
      unixChannel?.isActive == true && unixPath == path
        && FileManager.default.fileExists(atPath: path)
    }
  }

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
      if lock.withLock({
        unixChannel != nil
          && (unixPath != path || !FileManager.default.fileExists(atPath: path))
      }) {
        stopUnix()
      }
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
          let task = Task {
            let fm = FileManager.default
            try? fm.createDirectory(
              atPath: (path as NSString).deletingLastPathComponent,
              withIntermediateDirectories: true)
            try? fm.removeItem(atPath: path)
            let channel = try await self.makeBootstrap().bind(unixDomainSocketPath: path).get()
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            return channel
          }
          let created = ControlSocketBindAttempt(
            generation: unixGeneration, path: path, task: task)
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
            try? FileManager.default.removeItem(atPath: attempt.path ?? path)
            return callGeneration == unixGeneration ? .retry : .cancelled
          }
          unixBindAttempt = nil
          unixChannel = channel
          unixPath = attempt.path
          controlSocketLog.notice(
            site: "unix-open",
            "control socket unix listener open at \(attempt.path ?? path), generation "
              + "\(unixGeneration), admission limit \(policy.serviceConnections)")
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

  public func stopUnix() {
    let stopped = lock.withLock { () -> (Channel?, String?, Task<Channel, Error>?) in
      unixGeneration &+= 1
      defer {
        unixChannel = nil
        unixPath = nil
      }
      return (unixChannel, unixPath, unixBindAttempt?.task)
    }
    stopped.2?.cancel()
    stopped.0?.close(promise: nil)
    if let path = stopped.1 { try? FileManager.default.removeItem(atPath: path) }
    if stopped.0 != nil {
      controlSocketLog.notice(
        site: "unix-close",
        "control socket unix listener closed at \(stopped.1 ?? "?"), generation "
          + "\(lock.withLock { unixGeneration }), \(admission.connectionCount) connections open")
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

  // Internal acceptance-test observations; production admission still flows only through sockets.
  var debugConnectionCount: Int { admission.connectionCount }
  func debugConnectionCount(token: String) -> Int { admission.connectionCount(token: token) }

  private func makeBootstrap() -> ServerBootstrap {
    ServerBootstrap(group: Self.eventLoopGroup)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .serverChannelOption(ChannelOptions.backlog, value: Int32(policy.serviceConnections))
      // Pass-through: only notes an accept failure (EMFILE, ENFILE, ECONNABORTED…) with its errno.
      .serverChannelInitializer { channel in
        channel.pipeline.addHandler(ControlSocketAcceptErrorLogger())
      }
      .childChannelOption(
        ChannelOptions.writeBufferWaterMark,
        value: ChannelOptions.Types.WriteBufferWaterMark(
          low: policy.outputLowWatermark, high: policy.outputHighWatermark)
      )
      .childChannelOption(ChannelOptions.autoRead, value: true)
      .childChannelInitializer { [admission, handler, policy, pressureHandler] channel in
        guard let connectionID = admission.adopt(channel: channel) else {
          controlSocketLog.notice(
            site: "accept-overflow",
            "control socket connection refused with 503: \(admission.connectionCount) open at the "
              + "admission limit of \(policy.serviceConnections)")
          return channel.pipeline.addHandler(ControlSocketOverflowHandler())
        }
        controlSocketLog.notice(
          site: "accept",
          "control socket connection accepted: \(admission.connectionCount) open of "
            + "\(policy.serviceConnections)")
        let state = ControlSocketChannelState(channel: channel, policy: policy)
        let httpHandler = ControlSocketHTTPHandler(
          connectionID: connectionID,
          admission: admission,
          state: state,
          policy: policy,
          pressureHandler: pressureHandler,
          handler: handler)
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

  init(generation: UInt64, path: String? = nil, task: Task<Channel, Error>) {
    self.generation = generation
    self.path = path
    self.task = task
  }
}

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
    if shouldClose { channel.close(promise: nil) }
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
      if close { channel.close(promise: nil) }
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
    if shouldClose { channel.close(promise: nil) }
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

  init(channel: Channel, policy: ControlSocketLimitPolicy) {
    self.channel = channel
    self.policy = policy
  }

  var canEmitKeepalive: Bool { channel.isActive && channel.isWritable }

  func waitUntilWritable() async throws {
    if channel.isWritable { return }
    let promise = channel.eventLoop.makePromise(of: Void.self)
    lock.withLock {
      writableWaiters.append(promise)
      if outputTimeout == nil {
        outputTimeout = channel.eventLoop.scheduleTask(in: policy.outputIdleTimeout) {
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
    handler: @escaping ControlSocketServer.Handler
  ) {
    self.connectionID = connectionID
    self.admission = admission
    self.state = state
    self.policy = policy
    self.pressureHandler = pressureHandler
    self.handler = handler
  }

  func channelActive(context: ChannelHandlerContext) {
    lastResponse = context.eventLoop.makeSucceededFuture(())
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
      let token = bearerToken(headers)

      guard admission.register(token: token, on: connectionID) else {
        currentRejected = true
        reject(
          writer: writer, status: 429, reason: "Too Many Requests",
          retryAfter: true, channel: context.channel)
        return
      }
      switch admission.reserveHandler(token: token, connectionID: connectionID) {
      case .tokenLimited:
        currentRejected = true
        reject(
          writer: writer, status: 429, reason: "Too Many Requests",
          retryAfter: true, channel: context.channel)
        return
      case .globallyLimited:
        currentRejected = true
        pressureHandler?()
        reject(
          writer: writer, status: 503, reason: "Service Unavailable",
          retryAfter: true, channel: context.channel)
        return
      case .admitted(let reservationID):
        let body = ControlSocketRequestBody(
          maximumBytes: policy.maximumRequestBytes - headerBytes)
        currentBody = body
        outstanding += 1
        let request = ControlSocketRequest(
          method: head.method.rawValue, path: head.uri, headers: headers, body: body)
        let channel = context.channel
        let task = Task { [handler, admission, owner = self, channel] in
          await handler(request, writer)
          await writer.finishIfNeeded()
          admission.release(reservationID: reservationID)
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
    currentBody?.finish(ControlSocketServerError.connectionClosed)
    state.failOutputWaiters(ControlSocketServerError.connectionClosed)
    admission.close(connectionID: connectionID)
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: Error) {
    currentBody?.finish(error)
    context.close(promise: nil)
  }

  private func reject(
    writer: ControlSocketResponseWriter,
    status: Int,
    reason: String,
    retryAfter: Bool,
    channel: Channel
  ) {
    noteRejected(status: status)
    channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in
      Task {
        var headers = [("Content-Length", "0"), ("Connection", "close")]
        if retryAfter { headers.append(("Retry-After", "1")) }
        try? await writer.writeHead(status: status, reason: reason, headers: headers)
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
    noteRejected(status: response.status)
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
  private func noteRejected(status: Int) {
    controlSocketLog.notice(
      site: "reject-\(status)",
      "control socket request refused with \(status): \(admission.connectionCount) connections "
        + "open, service limit \(policy.serviceConnections), token limit \(policy.tokenConnections)")
  }

  private func armIdle(
    _ error: ControlSocketTimeout, timeout: TimeAmount, channel: Channel
  ) {
    idleTimer?.cancel()
    idleTimer = channel.eventLoop.scheduleTask(in: timeout) {
      self.currentBody?.finish(error)
      channel.close(promise: nil)
    }
  }

  private func bearerToken(_ headers: [String: String]) -> String {
    let authorization = headers["authorization"] ?? ""
    return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
  }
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

  func errorCaught(context: ChannelHandlerContext, error: Error) {
    controlSocketLog.notice(
      site: "accept-error", "control socket accept failed: \(describeSocketError(error))")
    context.fireErrorCaught(error)
  }
}
