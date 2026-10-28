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
    /// Charge this channel's write queue to `account` (the peer device's shared outbound byte
    /// allowance) from now on: bytes already pending move onto it, and `send` / the transport's
    /// completion keep it current. Channels that own an `OutboundBacklog` forward to
    /// `OutboundBacklog.bind(_:)`; wrappers (Multipath) forward to the legs they hold.
    func bindOutboundAccount(_ account: OutboundByteAccount)
}

extension FrameChannel {
    /// Default: a channel has no write-queue accounting to bind. Leaf channels with a backlog
    /// override this.
    public func bindOutboundAccount(_ account: OutboundByteAccount) {}
    /// Default: a channel doesn't know its transport. Host-accepted channels override this.
    public var transport: SyncTransportHint? { nil }
    /// Default: a channel doesn't track its write queue. Host-accepted channels override this.
    public var outboundBacklogBytes: Int? { nil }
    /// Default: no diagnostic-only byte count. The relay channel overrides this.
    public var diagnosticBufferedBytes: Int? { nil }
}

/// The write-queue byte count behind `FrameChannel.outboundBacklogBytes`: `enqueued` when a frame
/// is handed to the transport, `written` from the transport's completion for that frame.
///
/// Once bound to an ``OutboundByteAccount`` every pending byte is also charged there as in-flight,
/// so the peer/process budget sees what the transport still holds. `close()` releases whatever is
/// still pending: a dead connection never reports its completions, and would leak budget otherwise.
public final class OutboundBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    private var account: OutboundByteAccount?
    private var closed = false

    public init() {}

    public var bytes: Int { lock.withLock { pending } }

    public func enqueued(_ count: Int) {
        lock.withLock {
            // A closed backlog holds nothing: no completion will ever come for a late frame.
            guard !closed else { return }
            pending += count
            account?.addInFlight(count)
        }
    }

    public func written(_ count: Int) {
        lock.withLock {
            let released = min(max(0, count), pending)
            pending -= released
            account?.removeInFlight(released)
        }
    }

    /// Charges this backlog to `account`, moving the bytes already pending off any previous one.
    public func bind(_ account: OutboundByteAccount) {
        lock.withLock {
            guard !closed, self.account !== account else { return }
            self.account?.removeInFlight(pending)
            self.account = account
            account.addInFlight(pending)
        }
    }

    /// Releases everything still pending back to the bound account and stops charging. Idempotent.
    public func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            account?.removeInFlight(pending)
            pending = 0
        }
    }
}
