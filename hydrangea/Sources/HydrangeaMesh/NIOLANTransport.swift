import Foundation
import HydrangeaProtocol

#if !canImport(Network) && canImport(NIOCore) && canImport(NIOPosix) && (canImport(Glibc) || canImport(Musl))
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Musl
#endif

/// The LAN transport on platforms without Network.framework (Linux): the same TCP
/// listener and dialer as `LANListener`/`LANDialChannel`, over SwiftNIO. The bytes on the wire are
/// identical — four-byte big-endian length-prefixed frames carrying the Noise handshake and
/// sealed CBOR above — so a Linux node and a Mac pair and sync with each other unchanged.
///
/// What it does not do is Bonjour: nothing is advertised as `_nucleic._tcp`, and a `.bonjour`
/// endpoint stays undialable here. Peers reach this listener through the addresses the node
/// publishes (the pairing payload's LAN candidates, the paired-device row's `PeerAddresses`, the
/// rendezvous record), which is the same set a Mac falls back to when mDNS is blocked.
public final class NIOLANListener: SyncListener, @unchecked Sendable {
    private let preferredPorts: [UInt16]
    private let bindHosts: [String]
    private let lock = NSLock()
    private var serverChannel: (any Channel)?
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    /// - Parameters:
    ///   - preferredPorts: fixed ports to try in order, as for `LANListener`. Duplicates are
    ///     ignored; zero means "an ephemeral port" and ends the ladder.
    ///   - bindHost: the one address to bind. Nil binds every interface: dual-stack `::` first,
    ///     then `0.0.0.0` where the IPv6 stack is unavailable (a common container default).
    ///   - allowsEphemeralFallback: when no preferred port binds, let the OS choose one. A
    ///     configured listener turns this off so a busy port fails loudly instead of moving.
    public init(
        preferredPorts: [UInt16] = [],
        bindHost: String? = nil,
        allowsEphemeralFallback: Bool = true
    ) {
        var seen: Set<UInt16> = []
        var ports: [UInt16] = []
        for raw in preferredPorts where seen.insert(raw).inserted {
            ports.append(raw)
            if raw == 0 { break }
        }
        if allowsEphemeralFallback, ports.last != 0 { ports.append(0) }
        self.preferredPorts = ports
        self.bindHosts = bindHost.map { [$0] } ?? ["::", "0.0.0.0"]
    }

    /// The `LANListener(preferredPort:identityFingerprint:)` shape: the channel-stable port first,
    /// then the last persisted port, then ephemeral. The fingerprint is not used: it only feeds the
    /// Bonjour TXT record, which this listener does not publish.
    public convenience init(preferredPort: UInt16? = nil) {
        self.init(
            preferredPorts: [LANListenerPort.channelPreferred] + (preferredPort.map { [$0] } ?? []))
    }

    public func start() throws -> AsyncStream<any FrameChannel> {
        let (stream, continuation) = AsyncStream<any FrameChannel>.makeStream()
        lock.withLock { self.continuation = continuation }
        let channel: any Channel
        do {
            channel = try bind()
        } catch {
            lock.withLock { self.continuation = nil }
            continuation.finish()
            throw error
        }
        lock.withLock { serverChannel = channel }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.finishStream()
        }
        return stream
    }

    public func stop() {
        let channel = lock.withLock { () -> (any Channel)? in
            defer { serverChannel = nil }
            return serverChannel
        }
        channel?.close(promise: nil)
        finishStream()
    }

    /// The bound port once started — channel-stable when free, otherwise the persisted port,
    /// otherwise the OS-assigned fallback.
    public var assignedPort: UInt16? {
        lock.withLock { serverChannel?.localAddress?.port }.flatMap { UInt16(exactly: $0) }
    }

    private func finishStream() {
        let open = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        open?.finish()
    }

    fileprivate func accepted(_ channel: NIOLANChannel) {
        guard let continuation = lock.withLock({ self.continuation }) else {
            channel.close()
            return
        }
        continuation.yield(channel)
    }

    private func bind() throws -> any Channel {
        var lastError: (any Error)?
        for port in preferredPorts {
            for host in bindHosts {
                do {
                    return try makeBootstrap().bind(host: host, port: Int(port)).wait()
                } catch {
                    lastError = error
                }
            }
        }
        throw SyncTransportError.listenerFailed("\(lastError.map { "\($0)" } ?? "no port to bind")")
    }

    private func makeBootstrap() -> ServerBootstrap {
        ServerBootstrap(group: NIOLANTransport.group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [weak self] child in
                let (frames, continuation) = AsyncStream<Data>.makeStream(
                    bufferingPolicy: .unbounded)
                let handler = NIOLANFrameHandler(continuation: continuation)
                return child.pipeline.addHandler(handler).map {
                    let channel = NIOLANChannel(
                        channel: child, frames: frames, continuation: continuation,
                        transport: .lan)
                    if let self { self.accepted(channel) } else { channel.close() }
                }
            }
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .childChannelOption(NIOLANTransport.keepaliveIdle, value: NIOLANTransport.keepaliveSeconds)
            .childChannelOption(
                NIOLANTransport.keepaliveInterval, value: NIOLANTransport.keepaliveSeconds)
            .childChannelOption(NIOLANTransport.keepaliveCount, value: NIOLANTransport.keepaliveProbes)
    }
}

/// One TCP connection as a `FrameChannel`, accepted or dialed: de-frames inbound bytes with a
/// `FrameAccumulator` on the event loop, length-prefixes outbound frames. The frame handler is
/// installed before the channel reads, so no inbound bytes are missed before `frames()` is consumed.
public final class NIOLANChannel: FrameChannel, @unchecked Sendable {
    public let peerDescription: String
    public let transport: SyncTransportHint?
    private let channel: any Channel
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let backlog = OutboundBacklog()

    fileprivate init(
        channel: any Channel, frames: AsyncStream<Data>,
        continuation: AsyncStream<Data>.Continuation, transport: SyncTransportHint?
    ) {
        self.channel = channel
        self.stream = frames
        self.continuation = continuation
        self.transport = transport
        self.peerDescription = channel.remoteAddress.map(NIOLANTransport.describe) ?? "lan"
    }

    /// Dial `host:port` and resolve once TCP is connected (or throw on failure or timeout), so the
    /// caller always hands `SyncClient` a live pipe. Like `LANDialChannel`, the dial side does not
    /// tag a transport: the client knows which endpoint it chose.
    public static func dial(
        host: String, port: UInt16, timeout: Duration = .seconds(4)
    ) async throws -> NIOLANChannel {
        let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let handler = NIOLANFrameHandler(continuation: continuation)
        let milliseconds = max(1, timeout.components.seconds * 1_000
            + timeout.components.attoseconds / 1_000_000_000_000_000)
        do {
            let channel = try await ClientBootstrap(group: NIOLANTransport.group)
                .connectTimeout(.milliseconds(milliseconds))
                .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                .channelOption(NIOLANTransport.keepaliveIdle, value: NIOLANTransport.keepaliveSeconds)
                .channelOption(
                    NIOLANTransport.keepaliveInterval, value: NIOLANTransport.keepaliveSeconds)
                .channelOption(
                    NIOLANTransport.keepaliveCount, value: NIOLANTransport.keepaliveProbes)
                .channelInitializer { channel in channel.pipeline.addHandler(handler) }
                .connect(host: host, port: Int(port))
                .get()
            return NIOLANChannel(
                channel: channel, frames: frames, continuation: continuation, transport: nil)
        } catch let error as ChannelError {
            continuation.finish()
            if case .connectTimeout = error { throw PeerDialError.timedOut }
            throw PeerDialError.unreachable("\(error)")
        } catch {
            continuation.finish()
            throw PeerDialError.unreachable("\(error)")
        }
    }

    public func frames() -> AsyncStream<Data> { stream }

    public var outboundBacklogBytes: Int? { backlog.bytes }

    public func send(_ frame: Data) {
        // `writeAndFlush` off the loop enqueues in call order, which is the Noise nonce order the
        // caller's actor produced.
        var buffer = channel.allocator.buffer(capacity: frame.count + 4)
        buffer.writeBytes(WireFraming.frame(frame))
        let count = buffer.readableBytes
        backlog.enqueued(count)
        let promise = channel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { [backlog] _ in backlog.written(count) }
        channel.writeAndFlush(buffer, promise: promise)
    }

    public func bindOutboundAccount(_ account: OutboundByteAccount) {
        backlog.bind(account)
    }

    public func close() {
        backlog.close()
        continuation.finish()
        channel.close(promise: nil)
    }
}

private final class NIOLANFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let accumulator = FrameAccumulator()
    private let continuation: AsyncStream<Data>.Continuation

    init(continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        do {
            for frame in try accumulator.push(Data(buffer.readableBytesView)) {
                continuation.yield(frame)
            }
        } catch {
            // Oversize/garbage frame → drop the connection.
            continuation.finish()
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

enum NIOLANTransport {
    /// One process-wide loop group (NIO's singleton), shared by every listener and dial; a node
    /// holds a handful of peer connections, not thousands.
    static var group: MultiThreadedEventLoopGroup { .singleton }

    /// The same probe schedule `LANListener`/`LANDialChannel` set on Network.framework: a peer that
    /// sleeps or leaves the network without a FIN/RST fails within about a minute, which ends the
    /// frame stream so the host drops the session and the client redials.
    static let keepaliveSeconds: ChannelOptions.Types.SocketOption.Value = 15
    static let keepaliveProbes: ChannelOptions.Types.SocketOption.Value = 3

    static let keepaliveIdle = ChannelOptions.Types.SocketOption(
        level: .tcp, name: NIOBSDSocket.Option(rawValue: CInt(TCP_KEEPIDLE)))
    static let keepaliveInterval = ChannelOptions.Types.SocketOption(
        level: .tcp, name: NIOBSDSocket.Option(rawValue: CInt(TCP_KEEPINTVL)))
    static let keepaliveCount = ChannelOptions.Types.SocketOption(
        level: .tcp, name: NIOBSDSocket.Option(rawValue: CInt(TCP_KEEPCNT)))

    static func describe(_ address: SocketAddress) -> String {
        guard let ip = address.ipAddress, let port = address.port else { return "\(address)" }
        if case .v6 = address { return "[\(ip)]:\(port)" }
        return "\(ip):\(port)"
    }
}
#endif
