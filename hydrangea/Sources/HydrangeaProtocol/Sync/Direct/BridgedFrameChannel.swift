import Foundation

/// One bridge stream seen as a `FrameChannel` (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.1): the leg a
/// client C or a target B attaches to its `MultipathFrameChannel` in place of a punched socket.
/// `send` hands each frame to `sendBytes` (a `bridgeData` on the connection the stream rides);
/// inbound bytes arrive through `deliver(_:)`. The stream is ordered and reliable end to end
/// (every hop is), which is what the mux's direct-leg sequencing assumes; any loss shows up as
/// a gap or a finished stream, and the mux fails back to the relay without losing a frame.
///
/// It reports `.direct`: a bridged leg is a non-relay path like a punched one. Which Mac it goes
/// through is `bridgeDeviceID`.
public final class BridgedFrameChannel: FrameChannel, @unchecked Sendable {
    public let streamID: UInt64
    /// The Mac the stream goes through (as seen from this end: the bridge for a client, the
    /// bridge too for a target).
    public let bridgeDeviceID: String
    private let sendBytes: @Sendable (Data) -> Void
    private let closeStream: @Sendable () -> Void
    private let backlog: @Sendable () -> Int?

    private let lock = NSLock()
    private var continuation: AsyncStream<Data>.Continuation?
    private let stream: AsyncStream<Data>
    private var closed = false

    public init(
        streamID: UInt64,
        bridgeDeviceID: String,
        send: @escaping @Sendable (Data) -> Void,
        close: @escaping @Sendable () -> Void,
        backlog: @escaping @Sendable () -> Int? = { nil }
    ) {
        self.streamID = streamID
        self.bridgeDeviceID = bridgeDeviceID
        self.sendBytes = send
        self.closeStream = close
        self.backlog = backlog
        var c: AsyncStream<Data>.Continuation?
        self.stream = AsyncStream { c = $0 }
        self.continuation = c
    }

    public var peerDescription: String { "bridge:\(bridgeDeviceID.prefix(8))#\(streamID)" }
    public var transport: SyncTransportHint? { .direct }
    public var outboundBacklogBytes: Int? { backlog() }
    public func frames() -> AsyncStream<Data> { stream }

    public func send(_ frame: Data) {
        let open = lock.withLock { !closed }
        guard open else { return }
        sendBytes(frame)
    }

    /// Bytes that arrived for this stream.
    public func deliver(_ bytes: Data) {
        lock.withLock {
            guard !closed else { return }
            continuation?.yield(bytes)
        }
    }

    /// The far side (or the bridge) closed the stream: finish without sending a close.
    public func remoteClosed() {
        let c: AsyncStream<Data>.Continuation? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            defer { continuation = nil }
            return continuation
        }
        c?.finish()
    }

    public var isClosed: Bool { lock.withLock { closed } }

    /// Close from this end: tell the other side, then finish.
    public func close() {
        let c: AsyncStream<Data>.Continuation? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            defer { continuation = nil }
            return continuation
        }
        guard let c else { return }
        closeStream()
        c.finish()
    }
}
