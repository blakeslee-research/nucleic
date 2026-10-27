import Foundation
import HydrangeaProtocol

/// A `FrameChannel` over a raw, already-connected file descriptor. The Tailnet transport's
/// dial/accept calls hand back one end of a socketpair that the embedded tsnet node pumps
/// to/from the tailnet TCP stream (libtailscale: "a pipe(2) on which you can use read(2),
/// write(2), and close(2)"), so plain DispatchIO gives us a full-duplex byte stream. Framing
/// matches `LANChannel`/`NWFrameChannel`: `FrameAccumulator` de-frames inbound bytes,
/// `WireFraming` length-prefixes outbound frames.
///
/// TailscaleKit-independent on purpose — it works over any connected fd, which is also what
/// makes it unit-testable with an ordinary socketpair.
// The libc close(2), qualified through a free function because `FDFrameChannel.close()` shadows
// the unqualified name inside the type. Darwin on Apple platforms, Glibc/Musl on Linux (the
// static-linux SDK targets musl — the runner image's fully-static amd64 build), and the CRT's
// `_close` on Windows. Windows has no tsnet node to hand out an fd (TailscaleKit is a Darwin
// xcframework), so nothing reaches this there — but NucleicTailnet is in the Windows manifest
// as a NucleicCore dependency, so it still has to compile, and closing for real beats a
// no-op that would leak the descriptor if this ever did get wired up.
#if canImport(Darwin)
import Darwin
private func closeDescriptor(_ fd: Int32) { _ = Darwin.close(fd) }
#elseif canImport(Musl)
import Musl
private func closeDescriptor(_ fd: Int32) { _ = Musl.close(fd) }
#elseif canImport(Glibc)
import Glibc
private func closeDescriptor(_ fd: Int32) { _ = Glibc.close(fd) }
#elseif os(Windows)
import ucrt
private func closeDescriptor(_ fd: Int32) { _ = _close(fd) }
#endif

public final class FDFrameChannel: FrameChannel, @unchecked Sendable {
    public let peerDescription: String
    public let transport: SyncTransportHint? = .tailnet
    private let io: DispatchIO
    private let queue = DispatchQueue(label: "nucleic.tailnet.channel")
    private let accumulator = FrameAccumulator()
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let backlog = OutboundBacklog()

    /// Wrap a connected, bidirectional fd. The channel takes ownership: the fd is closed
    /// exactly once, when the channel closes (or fails).
    public init(fd: Int32, peerDescription: String) {
        self.peerDescription = peerDescription
        var cont: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont
        // The fd parameter is `dispatch_fd_t`, which is Int32 on POSIX but Int on Windows, so
        // a raw Int32 doesn't type-check there. `numericCast` infers the destination width
        // instead of naming the type — the typealias itself isn't in scope on Linux.
        io = DispatchIO(type: .stream, fileDescriptor: numericCast(fd), queue: queue) { _ in
            closeDescriptor(fd)
        }
        io.setLimit(lowWater: 1)
        receiveLoop()
    }

    public func frames() -> AsyncStream<Data> { stream }

    public var outboundBacklogBytes: Int? { backlog.bytes }

    public func send(_ frame: Data) {
        let framed = WireFraming.frame(frame)
        let count = framed.count
        let dispatchData = framed.withUnsafeBytes { DispatchData(bytes: $0) }
        backlog.enqueued(count)
        io.write(offset: 0, data: dispatchData, queue: queue) { [weak self, backlog] done, _, error in
            guard done else { return }
            backlog.written(count)
            if error != 0 { self?.teardown() }
        }
    }

    public func bindOutboundAccount(_ account: OutboundByteAccount) {
        backlog.bind(account)
    }

    public func close() { teardown() }

    private func teardown() {
        backlog.close()
        io.close(flags: .stop)
        continuation.finish()
    }

    private func receiveLoop() {
        io.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                if let frames = try? self.accumulator.push(Data(data)) {
                    for frame in frames { self.continuation.yield(frame) }
                } else {
                    // Oversize/garbage frame → drop the connection (same as LANChannel).
                    self.teardown()
                    return
                }
            }
            if done {
                // EOF or error — either way the peer is gone.
                self.teardown()
            }
        }
    }
}
