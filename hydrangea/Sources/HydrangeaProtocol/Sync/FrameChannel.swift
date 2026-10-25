import Foundation

/// A bidirectional, ordered pipe of whole frames — the one transport seam shared by the host
/// server, the iOS client, and tests (SYNC_PROTOCOL §2 layer cake). Frames delivered by
/// `frames()` are already de-framed (length prefix stripped by the implementation); `send`
/// re-frames. The LAN implementation wraps NWConnection; tests use an in-memory pair.
public protocol FrameChannel: AnyObject, Sendable {
    /// Short, non-sensitive description for logs (e.g. "192.168.1.5:51900").
    var peerDescription: String { get }
    /// Which transport carries this channel, when known (host-accepted channels tag themselves —
    /// `LANChannel` → `.lan`, the tailnet fd channel → `.tailnet`, the relay room channel →
    /// `.relay`). `nil` for channels that don't self-identify (client dial legs, in-memory test
    /// pipes). The host reads this to notice specifically when a *LAN* connection drops, so it can
    /// nudge the departed device onto a non-local transport (SYNC_PROTOCOL §3.2).
    var transport: SyncTransportHint? { get }
    /// Ordered inbound frames; the stream finishes when the peer disconnects.
    func frames() -> AsyncStream<Data>
    /// Enqueue one frame. Synchronous so sealing + enqueuing stay atomic within one actor
    /// method, keeping the Noise per-direction nonce order identical to the wire order.
    func send(_ frame: Data)
    func close()
    /// Bytes handed to `send` that the transport has not finished writing yet (length prefixes
    /// included), or nil when the channel cannot tell. `send` never blocks, so a peer that drains
    /// slower than the host writes grows this without bound; `ConnectionHandler` reads it to defer
    /// wholesale snapshots and to drop a connection that falls too far behind.
    var outboundBacklogBytes: Int? { get }
    /// Bytes the transport holds for this channel that `outboundBacklogBytes` does not report
    /// (nil when it cannot tell). Diagnostics only: nothing gates, defers or sheds on it, so a
    /// channel that reports here (the relay WebSocket) is counted in the queue totals without
    /// engaging back-pressure. A channel that reports `outboundBacklogBytes` need not report here.
    var diagnosticBufferedBytes: Int? { get }
}

extension FrameChannel {
    /// Default: a channel doesn't know its transport. Host-accepted channels override this.
    public var transport: SyncTransportHint? { nil }
    /// Default: a channel doesn't track its write queue. Host-accepted channels override this.
    public var outboundBacklogBytes: Int? { nil }
    /// Default: no diagnostic-only byte count. The relay channel overrides this.
    public var diagnosticBufferedBytes: Int? { nil }
}

/// The write-queue byte count behind `FrameChannel.outboundBacklogBytes`: `enqueued` when a frame
/// is handed to the transport, `written` from the transport's completion for that frame.
public final class OutboundBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0

    public init() {}

    public var bytes: Int { lock.withLock { pending } }
    public func enqueued(_ count: Int) { lock.withLock { pending += count } }
    public func written(_ count: Int) { lock.withLock { pending = max(0, pending - count) } }
}
