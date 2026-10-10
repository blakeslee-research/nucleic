import HydrangeaMesh
#if os(Windows)
import Foundation
import NIOCore
import NIOPosix
import HydrangeaProtocol

/// Loopback-only sync listener for the WinUI renderer (WINDOWS_PORT §2.4/§11).
///
/// The ordinary LAN listener uses Network.framework and is excluded on Windows. The renderer
/// still enters the same ``SyncHost`` as every remote client, so hostd adds this private listener
/// to the transport composite and publishes its ephemeral port in `run/hostd.json`.
public final class NIOLocalSyncListener: SyncListener, @unchecked Sendable {
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    private let lock = NSLock()
    private var serverChannel: (any Channel)?
    private var connectionStream: AsyncStream<any FrameChannel>?
    private var connectionContinuation: AsyncStream<any FrameChannel>.Continuation?
    private var boundPort: UInt16?

    public init() {}

    public var assignedPort: UInt16? { lock.withLock { boundPort } }

    public func start() throws -> AsyncStream<any FrameChannel> {
        let existing: AsyncStream<any FrameChannel>? = lock.withLock {
            guard serverChannel?.isActive == true else { return nil }
            return connectionStream
        }
        if let existing { return existing }

        let (stream, continuation) =
            AsyncStream<any FrameChannel>.makeStream(bufferingPolicy: .unbounded)
        let bootstrap = ServerBootstrap(group: Self.group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { channel in
                let framed = NIOAcceptedFrameChannel(channel: channel)
                return channel.pipeline.addHandler(framed.inboundHandler).map {
                    continuation.yield(framed)
                }
            }

        do {
            let server = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
            guard let port = server.localAddress?.port,
                  let publishedPort = UInt16(exactly: port), publishedPort > 0 else {
                server.close(promise: nil)
                throw SyncTransportError.listenerFailed(
                    "NIO loopback bind completed without an assigned port")
            }
            lock.withLock {
                serverChannel = server
                connectionStream = stream
                connectionContinuation = continuation
                boundPort = publishedPort
            }
            return stream
        } catch {
            continuation.finish()
            throw SyncTransportError.listenerFailed("NIO loopback bind failed: \(error)")
        }
    }

    public func stop() {
        let resources = lock.withLock {
            let result = (serverChannel, connectionContinuation)
            serverChannel = nil
            connectionStream = nil
            connectionContinuation = nil
            boundPort = nil
            return result
        }
        resources.1?.finish()
        resources.0?.close(promise: nil)
    }
}

/// One accepted Winsock connection adapted to the protocol's four-byte framed channel.
private final class NIOAcceptedFrameChannel: FrameChannel, @unchecked Sendable {
    let peerDescription: String
    let transport: SyncTransportHint? = .lan
    let inboundHandler: NIOAcceptedFrameInboundHandler

    private let channel: any Channel
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(channel: any Channel) {
        self.channel = channel
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.stream = stream
        self.continuation = continuation
        self.inboundHandler = NIOAcceptedFrameInboundHandler(continuation: continuation)
        self.peerDescription = channel.remoteAddress.map(String.init(describing:)) ?? "loopback"
    }

    func frames() -> AsyncStream<Data> { stream }

    func send(_ frame: Data) {
        var buffer = channel.allocator.buffer(capacity: frame.count + 4)
        buffer.writeBytes(WireFraming.frame(frame))
        channel.writeAndFlush(buffer, promise: nil)
    }

    func close() {
        continuation.finish()
        channel.close(promise: nil)
    }
}

private final class NIOAcceptedFrameInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let accumulator = FrameAccumulator()
    private let continuation: AsyncStream<Data>.Continuation

    init(continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        do {
            for frame in try accumulator.push(Data(bytes)) { continuation.yield(frame) }
        } catch {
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
#endif
