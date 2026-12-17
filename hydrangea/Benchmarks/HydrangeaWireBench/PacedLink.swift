import Foundation
import HydrangeaProtocol

// A realistic transport for in-process connection pairs (the rules forbid instant delivery):
// each direction is an in-order queue that serialises frames at a line rate (frame bytes plus the
// 4-byte length prefix), then adds a one-way propagation delay, on a dedicated pump thread (never
// a cooperative-pool thread). `outboundBacklogBytes` reports what the line has not finished
// writing, as the NIO and Network.framework channels do, so the host's own backpressure behaves
// as it does on a socket. Rate 0 with no delay is an unlimited in-memory pipe (delivery is
// synchronous, like `MemoryChannel`).

struct LinkModel: Sendable {
    /// Bytes per second the line serialises; 0 = unlimited.
    var bytesPerSecond: Double
    var oneWayLatencyNanos: UInt64

    static let unlimited = LinkModel(bytesPerSecond: 0, oneWayLatencyNanos: 0)

    static func mbps(_ mbps: Double, latencyMicros: Int) -> LinkModel {
        LinkModel(bytesPerSecond: mbps * 1_000_000 / 8, oneWayLatencyNanos: UInt64(latencyMicros) * 1000)
    }

    var isInstant: Bool { bytesPerSecond == 0 && oneWayLatencyNanos == 0 }

    var label: String {
        bytesPerSecond == 0 ? "unlimited" : "\(Int(bytesPerSecond * 8 / 1_000_000))mbps"
    }
}

/// Runs closures at their deadlines, in deadline order, on one dedicated thread.
final class LinkPump: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [(at: UInt64, run: () -> Void)] = []
    private var stopped = false
    private var started = false

    func schedule(at: UInt64, _ run: @escaping () -> Void) {
        condition.lock()
        // Sorted insert: the data and write-complete events of different frames interleave.
        var index = items.count
        while index > 0, items[index - 1].at > at { index -= 1 }
        items.insert((at, run), at: index)
        if !started {
            started = true
            let thread = Thread { [self] in loop() }
            thread.name = "wirebench.link"
            thread.stackSize = 1 << 20
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true
        items.removeAll()
        condition.signal()
        condition.unlock()
    }

    private func loop() {
        condition.lock()
        while !stopped {
            guard let first = items.first else {
                condition.wait()
                continue
            }
            let now = nowNanos()
            if first.at > now {
                let remaining = first.at - now
                if remaining > 400_000 {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: Double(remaining - 250_000) / 1e9))
                } else {
                    condition.unlock()
                    while nowNanos() < first.at { Thread.sleep(forTimeInterval: 0) }
                    condition.lock()
                }
                continue
            }
            items.removeFirst()
            condition.unlock()
            first.run()
            condition.lock()
        }
        condition.unlock()
    }
}

/// One end of a modelled link. Its `send` is the sender's line; frames arrive on the peer.
final class PacedChannel: FrameChannel, @unchecked Sendable {
    let peerDescription: String
    var transport: SyncTransportHint? { .lan }
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let model: LinkModel
    private let pump = LinkPump()
    private let backlog = OutboundBacklog()
    private let lock = NSLock()
    private var lineFreeAt: UInt64 = 0
    private var peer: PacedChannel?
    private var sentFrames = 0
    private var sentBytes = 0
    private var sendHook: (@Sendable (Int, UInt64) -> Void)?

    private init(name: String, model: LinkModel) {
        peerDescription = name
        self.model = model
        var cont: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont
    }

    static func pair(model: LinkModel) -> (client: PacedChannel, server: PacedChannel) {
        let a = PacedChannel(name: "bench-client", model: model)
        let b = PacedChannel(name: "bench-server", model: model)
        a.peer = b
        b.peer = a
        return (a, b)
    }

    /// Called on every `send` with (frame bytes, send instant in uptime nanoseconds).
    func onSend(_ hook: (@Sendable (Int, UInt64) -> Void)?) { lock.withLock { sendHook = hook } }

    var framesSent: Int { lock.withLock { sentFrames } }
    var bytesSent: Int { lock.withLock { sentBytes } }

    func frames() -> AsyncStream<Data> { stream }

    var outboundBacklogBytes: Int? { backlog.bytes }

    func bindOutboundAccount(_ account: OutboundByteAccount) { backlog.bind(account) }

    func send(_ frame: Data) {
        let wire = frame.count + 4
        backlog.enqueued(wire)
        let sentAt = nowNanos()
        let hook: (@Sendable (Int, UInt64) -> Void)? = lock.withLock {
            sentFrames += 1
            sentBytes += frame.count
            return sendHook
        }
        hook?(frame.count, sentAt)
        guard let peer else { return }
        if model.isInstant {
            backlog.written(wire)
            peer.continuation.yield(frame)
            return
        }
        let serialization = model.bytesPerSecond > 0
            ? UInt64(Double(wire) / model.bytesPerSecond * 1e9) : 0
        let doneAt: UInt64 = lock.withLock {
            let start = max(sentAt, lineFreeAt)
            lineFreeAt = start + serialization
            return lineFreeAt
        }
        let backlog = self.backlog
        pump.schedule(at: doneAt) { backlog.written(wire) }
        let target = peer.continuation
        pump.schedule(at: doneAt + model.oneWayLatencyNanos) { target.yield(frame) }
    }

    func close() {
        backlog.close()
        continuation.finish()
        peer?.continuation.finish()
        pump.stop()
    }
}
