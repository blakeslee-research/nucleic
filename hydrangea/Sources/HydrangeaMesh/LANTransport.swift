import Foundation
import HydrangeaProtocol

#if canImport(Network)
import Network
import os

/// The LAN transport (SYNC_PROTOCOL §3.1): advertises `_nucleic._tcp` via Bonjour and
/// accepts TCP connections, wrapping each in a `LANChannel`. TLS is *not* relied on for
/// secrecy — Noise provides E2EE + mutual auth above this; the TCP layer is just bytes.
public final class LANListener: SupervisedSyncListener, @unchecked Sendable {
    public static let serviceType = "_nucleic._tcp"

    /// A fixed port per coexisting release channel (`LANListenerPort`, shared with the NIO
    /// listener on platforms without Network.framework).
    public static var channelPreferredPort: UInt16 { LANListenerPort.channelPreferred }

    private let preferredPorts: [NWEndpoint.Port]
    private let fingerprint: String
    /// The Bonjour instance name; nil lets the system use the computer name (node tenancy T0).
    private let serviceName: String?
    /// Bind only `preferredPorts`, never the ephemeral fallback, and keep retrying them after a
    /// failed bind (node tenancy T0: a daemon's configured port).
    private let strict: Bool
    private let queue = DispatchQueue(label: "nucleic.sync.listener")
    private var listener: NWListener?
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    /// - Parameters:
    ///   - preferredPorts: fixed ports to try in order. Production supplies the channel-scoped
    ///     stable port first and the last persisted port second; if neither binds, the OS chooses an
    ///     ephemeral port. Duplicates and zero are ignored.
    ///   - identityFingerprint: the host static-key fingerprint, advertised in the TXT record
    ///     so a browsing client can sanity-check before connecting (structural metadata only).
    ///   - serviceName: the Bonjour instance name; nil (the default) lets the system name it.
    ///   - strict: bind only `preferredPorts` (no ephemeral fallback, no skipping a port that just
    ///     failed). False (the default) keeps the ladder described above.
    public init(
        preferredPorts: [UInt16] = [], identityFingerprint: String, serviceName: String? = nil,
        strict: Bool = false
    ) {
        var seen: Set<UInt16> = []
        self.preferredPorts = preferredPorts.compactMap { raw in
            guard raw > 0, seen.insert(raw).inserted else { return nil }
            return NWEndpoint.Port(rawValue: raw)
        }
        self.fingerprint = identityFingerprint
        self.serviceName = serviceName
        self.strict = strict
    }

    /// Compatibility initializer for callers that only have one persisted preference.
    public convenience init(preferredPort: UInt16? = nil, identityFingerprint: String) {
        self.init(
            preferredPorts: [Self.channelPreferredPort] + (preferredPort.map { [$0] } ?? []),
            identityFingerprint: identityFingerprint)
    }

    public func start() throws -> AsyncStream<any FrameChannel> {
        let (listener, requestedPort) = try Self.bind(bindLadder(), strict: strict)
        lock.withLock {
            self.listener = listener
            self.requestedPort = requestedPort
            reachedReady = false
        }

        let txt = NWTXTRecord([
            "fp": fingerprint,
            "v": String(SyncProtocol.defaultOutboundVersion),
        ])
        listener.service = NWListener.Service(
            name: serviceName, type: Self.serviceType, txtRecord: txt)

        let stream = AsyncStream<any FrameChannel> { continuation in
            self.continuation = continuation
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let channel = LANChannel(connection: connection, queue: self.queue)
            self.continuation?.yield(channel)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                let port = listener.port?.rawValue
                lock.withLock {
                    reachedReady = true
                    if let port { lastBound = port }
                    unbindablePorts = []
                }
            case .failed(let error):
                acceptStreamEnded(listener, reason: Self.termination(error))
            case .cancelled:
                acceptStreamEnded(listener, reason: .cancelled)
            default:
                break
            }
        }
        listener.start(queue: queue)
        return stream
    }

    public func stop() {
        // Cleared before the cancel, so the `.cancelled` it causes is not reported as a death.
        let listener = lock.withLock { () -> NWListener? in
            defer { self.listener = nil }
            return self.listener
        }
        listener?.cancel()
        continuation?.finish()
    }

    /// The live listener port once ready — channel-stable when free, otherwise the persisted port,
    /// otherwise the OS-assigned fallback. Feeds the LAN candidate set and is persisted for the
    /// next launch's second-choice bind.
    public var assignedPort: UInt16? { lock.withLock { listener?.port?.rawValue } }

    // Supervision (atlas 2026-10-28): `.failed` used to finish the accept stream without a log or
    // a restart, leaving the Mac refusing every peer until relaunch. The listener now reports why
    // its stream ended and `SyncHost` rebinds it.
    private let lock = NSLock()
    private var terminationHandler: (@Sendable (SyncListenerTermination) -> Void)?
    private var lastBound: UInt16?
    /// The fixed port the current start asked for (nil for `.any`), and whether it became ready.
    private var requestedPort: UInt16?
    private var reachedReady = false
    /// Fixed ports whose listener failed before it was ever ready: NWListener reports a bind
    /// failure (EADDRINUSE) asynchronously, so the next rebind skips them down the ladder. Cleared
    /// once any listener is ready.
    private var unbindablePorts: Set<UInt16> = []

    public var lastBoundPort: UInt16? { lock.withLock { lastBound } }

    public var supervisedLeaves: [SupervisedListenerRoute] {
        [SupervisedListenerRoute(leaf: self) { try self.start() }]
    }

    public func setTerminationHandler(_ handler: (@Sendable (SyncListenerTermination) -> Void)?) {
        lock.withLock { terminationHandler = handler }
    }

    private func acceptStreamEnded(_ ended: NWListener, reason: SyncListenerTermination) {
        let report = lock.withLock {
            () -> (handler: (@Sendable (SyncListenerTermination) -> Void)?, neverReady: Bool)? in
            // `stop()` already cleared it, or a previous start's listener is reporting late.
            guard let current = listener, current === ended else { return nil }
            listener = nil
            if !reachedReady, let requestedPort { unbindablePorts.insert(requestedPort) }
            return (terminationHandler, !reachedReady)
        }
        guard let report else { return }
        // A failed NWListener still holds its resources until it is cancelled.
        if case .failed = reason { ended.cancel() }
        continuation?.finish()
        let port = (report.neverReady ? requestedPort : lastBoundPort).map(String.init) ?? "any"
        let phase = report.neverReady ? "failed to bind" : "ended"
        meshLifecycleLog.error(
            "LAN NWListener \(phase, privacy: .public) port=\(port, privacy: .public) reason=\(reason.description, privacy: .public)")
        report.handler?(reason)
    }

    private static func termination(_ error: NWError) -> SyncListenerTermination {
        if case .posix(let code) = error {
            return .failed(domain: "posix", code: Int(code.rawValue), errno: code.rawValue)
        }
        let nsError = error as NSError
        return .failed(domain: nsError.domain, code: nsError.code, errno: nil)
    }

    /// The last bound port first (a rebind keeps the address peers know), then the configured
    /// ladder, minus any port that just failed to bind.
    private func bindLadder() -> [NWEndpoint.Port] {
        // Strict: the configured ports and nothing else, retried after a failure.
        if strict { return preferredPorts }
        return lock.withLock {
            var ladder = preferredPorts
            if let lastBound, let port = NWEndpoint.Port(rawValue: lastBound) {
                ladder.removeAll { $0 == port }
                ladder.insert(port, at: 0)
            }
            ladder.removeAll { unbindablePorts.contains($0.rawValue) }
            return ladder
        }
    }

    /// The TCP parameters every accepted connection inherits. Split out so a test can read the
    /// options back (`LANNoDelayTests`).
    static func listenerParameters() -> NWParameters {
        // Enable TCP keepalive on accepted connections (the inbound mirror of `LANDialChannel`):
        // a phone that suspends or drops off Wi-Fi without a FIN/RST otherwise leaves the socket
        // half-open, and `LANChannel` never sees an EOF — so the OS-level probe is what fails the
        // dead connection and ends the frame stream. The app-level liveness watchdog in
        // `ConnectionHandler` is the transport-agnostic backstop; this makes the common LAN case
        // tear down promptly and cleanly.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 15
        tcp.keepaliveCount = 3
        // Frames are length-prefixed request/response traffic (pings, acks, small control
        // messages) interleaved with bulk frames: Nagle plus the peer's delayed ACK would hold a
        // small frame back for up to ~40 ms behind an unacknowledged bulk write. The NIO
        // listener already sets `TCP_NODELAY` (`NIOLANTransport`); this is the Network.framework
        // side of the same rule.
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true
        return params
    }

    /// Bind the channel-stable port, then the previous successful port, then an ephemeral port.
    /// Only the final `.any` failure is a true "can't listen". Returns the fixed port asked for,
    /// nil for the ephemeral fallback.
    private static func bind(
        _ preferred: [NWEndpoint.Port], strict: Bool = false
    ) throws -> (NWListener, UInt16?) {
        func make(_ port: NWEndpoint.Port) throws -> NWListener {
            try NWListener(using: listenerParameters(), on: port)
        }
        for port in preferred {
            if let listener = try? make(port) { return (listener, port.rawValue) }
        }
        if strict {
            let ports = preferred.map { String($0.rawValue) }.joined(separator: ", ")
            throw SyncTransportError.listenerFailed("cannot listen on the configured port \(ports)")
        }
        do { return (try make(.any), nil) }
        catch { throw SyncTransportError.listenerFailed("\(error)") }
    }
}

/// Wraps one `NWConnection` as a `FrameChannel`: de-frames inbound bytes with a
/// `FrameAccumulator`, length-prefixes outbound frames. Starts receiving immediately so no
/// inbound bytes are missed before `frames()` is consumed.
public final class LANChannel: FrameChannel, @unchecked Sendable {
    public let peerDescription: String
    public let transport: SyncTransportHint? = .lan
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let accumulator = FrameAccumulator()
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let backlog = OutboundBacklog()

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        switch connection.endpoint {
        case .hostPort(let host, let port): peerDescription = "\(host):\(port)"
        default: peerDescription = "\(connection.endpoint)"
        }
        var cont: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.continuation.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    public func frames() -> AsyncStream<Data> { stream }

    public var outboundBacklogBytes: Int? { backlog.bytes }

    public func send(_ frame: Data) {
        // Network.framework queues every send in process memory until the peer's receive window
        // takes it, so the completion is the only signal of how far behind the peer is.
        let framed = WireFraming.frame(frame)
        let count = framed.count
        backlog.enqueued(count)
        connection.send(content: framed, completion: .contentProcessed { [backlog] _ in
            backlog.written(count)
        })
    }

    public func bindOutboundAccount(_ account: OutboundByteAccount) {
        backlog.bind(account)
    }

    public func close() {
        // NW may never run .contentProcessed for sends cancelled with the connection.
        backlog.close()
        connection.cancel()
        continuation.finish()
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if let frames = try? self.accumulator.push(data) {
                    for frame in frames { self.continuation.yield(frame) }
                } else {
                    // Oversize/garbage frame → drop the connection.
                    self.close(); return
                }
            }
            if isComplete || error != nil {
                self.continuation.finish()
                return
            }
            self.receiveLoop()
        }
    }
}
#endif
