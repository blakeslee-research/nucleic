import Foundation

/// An ordered, byte-counted queue in front of an async sender. `FrameChannel.send` is
/// synchronous and must keep frame order, while sending on a `SyncClient` or a host connection
/// is an actor hop; one consumer task drains the queue in order. `queuedBytes` is what the
/// stream reports as its backlog.
public final class BridgeOutbox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    private let continuation: AsyncStream<Data>.Continuation
    private let task: Task<Void, Never>

    public init(send: @escaping @Sendable (Data) async -> Void) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        let counter = Counter()
        self.task = Task { for await chunk in stream { await send(chunk); counter.drained(chunk.count) } }
        counter.owner = self
    }

    private final class Counter: @unchecked Sendable {
        weak var owner: BridgeOutbox?
        func drained(_ n: Int) { owner?.drained(n) }
    }

    private func drained(_ n: Int) { lock.withLock { bytes -= n } }

    public func enqueue(_ chunk: Data) {
        lock.withLock { bytes += chunk.count }
        continuation.yield(chunk)
    }

    public var queuedBytes: Int { lock.withLock { bytes } }

    /// Stop after what is queued; nothing enqueued later is sent.
    public func finish() { continuation.finish() }
    public func cancel() {
        continuation.finish()
        task.cancel()
    }
}

/// A client's bridge streams on its connection to one bridge Mac (HYDRANGEA_BRIDGED_DIRECT_PLAN.md
/// §3.3, steps 2–5): allocates stream ids, sends `bridgeOpen`, and routes the bridge's
/// `bridgeOpened` / `bridgeData` / `bridgeClosed` (from `SyncClient.setBridgeSink`) to the right
/// `BridgedFrameChannel`.
public actor BridgeStreamTable {
    public let bridgeDeviceID: String
    private let send: @Sendable (ClientMsg) async -> Void
    private var nextStreamID: UInt64 = 1
    private var channels: [UInt64: BridgedFrameChannel] = [:]
    private var outboxes: [UInt64: BridgeOutbox] = [:]
    private var pendingOpens: [UInt64: CheckedContinuation<Bool, Never>] = [:]

    public init(bridgeDeviceID: String, send: @escaping @Sendable (ClientMsg) async -> Void) {
        self.bridgeDeviceID = bridgeDeviceID
        self.send = send
    }

    /// Open a stream to `targetDeviceID` through this bridge. Returns the channel once the
    /// bridge answers `bridgeOpened`, or nil on `bridgeClosed`, timeout, or too many streams.
    /// Bytes that arrive before the caller attaches the channel are buffered in it.
    /// `originDeviceID` is set only by a bridge opening the onward stream on behalf of its client.
    public func open(
        targetDeviceID: String, token: Data, originDeviceID: String? = nil,
        timeout: Duration = .seconds(10)
    ) async -> BridgedFrameChannel? {
        guard channels.count < BridgeLimits.maxStreamsPerConnection else { return nil }
        let streamID = nextStreamID
        nextStreamID += 1
        let send = self.send
        let outbox = BridgeOutbox { chunk in
            await send(.bridgeData(BridgeData(streamID: streamID, bytes: chunk)))
        }
        let channel = BridgedFrameChannel(
            streamID: streamID, bridgeDeviceID: bridgeDeviceID,
            send: { outbox.enqueue($0) },
            close: { [weak self] in Task { await self?.closeLocally(streamID) } },
            backlog: { outbox.queuedBytes })
        channels[streamID] = channel
        outboxes[streamID] = outbox
        await send(.bridgeOpen(BridgeOpen(
            streamID: streamID, targetDeviceID: targetDeviceID, token: token,
            originDeviceID: originDeviceID)))
        let opened = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            pendingOpens[streamID] = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.resolveOpen(streamID, false)
            }
        }
        guard opened, let live = channels[streamID], !live.isClosed else {
            await closeLocally(streamID)
            return nil
        }
        return live
    }

    private func resolveOpen(_ streamID: UInt64, _ opened: Bool) {
        pendingOpens.removeValue(forKey: streamID)?.resume(returning: opened)
    }

    /// Route one bridge event from the bridge connection's sink. Offer replies are not this
    /// table's (they arrive on the target's connection).
    public func handle(_ event: BridgeClientEvent) {
        switch event {
        case .opened(let opened):
            resolveOpen(opened.streamID, true)
        case .data(let data):
            channels[data.streamID]?.deliver(data.bytes)
        case .closed(let close):
            resolveOpen(close.streamID, false)
            channels.removeValue(forKey: close.streamID)?.remoteClosed()
            outboxes.removeValue(forKey: close.streamID)?.cancel()
        case .offerReply:
            break
        }
    }

    /// The channel's own `close()`: tell the bridge, drop the stream.
    private func closeLocally(_ streamID: UInt64) async {
        resolveOpen(streamID, false)
        guard let channel = channels.removeValue(forKey: streamID) else { return }
        outboxes.removeValue(forKey: streamID)?.finish()
        channel.remoteClosed()
        await send(.bridgeClose(BridgeClose(streamID: streamID, reason: .complete)))
    }

    /// The connection to the bridge ended: every stream on it is gone.
    public func connectionEnded() {
        for id in Array(pendingOpens.keys) { resolveOpen(id, false) }
        for channel in channels.values { channel.remoteClosed() }
        for outbox in outboxes.values { outbox.cancel() }
        channels.removeAll()
        outboxes.removeAll()
    }

    public var openStreamCount: Int { channels.count }
}

/// Replies to `bridgeOffer` on a target connection, matched by token.
public final class BridgeOfferReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [Data: CheckedContinuation<BridgeOfferReply?, Never>] = [:]

    public init() {}

    public func deliver(_ reply: BridgeOfferReply) {
        let waiter = lock.withLock { waiters.removeValue(forKey: reply.token) }
        waiter?.resume(returning: reply)
    }

    public func wait(token: Data, timeout: Duration) async -> BridgeOfferReply? {
        await withCheckedContinuation { (cont: CheckedContinuation<BridgeOfferReply?, Never>) in
            lock.withLock { waiters[token] = cont }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.expire(token)
            }
        }
    }

    private func expire(_ token: Data) {
        let waiter = lock.withLock { waiters.removeValue(forKey: token) }
        waiter?.resume(returning: nil)
    }

    public func finish() {
        let all = lock.withLock { () -> [CheckedContinuation<BridgeOfferReply?, Never>] in
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in all { waiter.resume(returning: nil) }
    }
}

/// The bridged-or-relay choice (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.5, owner decision: by
/// measured round-trip time). The relay is metered, so the bridge wins unless it is clearly
/// slower: its median round trip above the relay's by more than 20 % plus 15 ms. An unmeasured
/// relay favours the bridge; an unmeasured bridge never wins.
public enum BridgePathChoice {
    public static let relativeMargin = 1.2
    public static let absoluteMarginMilliseconds = 15.0
    /// Probes per leg when choosing.
    public static let samples = 3
    /// Consecutive slower readings, one per poll while riding the bridge, before failing back.
    public static let slowerStreakToFailBack = 3

    public static func prefersRelay(legMilliseconds: Double?, relayMilliseconds: Double?) -> Bool {
        guard let leg = legMilliseconds else { return true }
        guard let relay = relayMilliseconds else { return false }
        return leg > relay * relativeMargin + absoluteMarginMilliseconds
    }

    /// Median round trip on each leg, `samples` probes each, interleaved so a burst of load
    /// does not land on one leg only. Nil for a leg that never answered.
    public static func measure(
        _ mux: MultipathFrameChannel, samples: Int = samples
    ) async -> (leg: Double?, relay: Double?) {
        var leg: [Double] = []
        var relay: [Double] = []
        for _ in 0..<max(1, samples) {
            if let d = await mux.measureRoundTrip(on: .attached) { leg.append(milliseconds(d)) }
            if let d = await mux.measureRoundTrip(on: .relay) { relay.append(milliseconds(d)) }
        }
        return (median(leg), median(relay))
    }

    static func milliseconds(_ d: Duration) -> Double {
        DirectAttemptOutcome.seconds(d) * 1000
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}

/// One bridged-upgrade attempt from the client (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.3): offer
/// to the target over the relay session, open the stream through the bridge, attach it to the
/// session's mux, and switch once the authenticated probe proves the path.
public enum BridgeUpgrade {
    public static func attempt(
        number: Int,
        mux: MultipathFrameChannel,
        targetDeviceID: String,
        bridge: BridgeStreamTable,
        offerReplies: BridgeOfferReplyBox,
        sendToTarget: @escaping @Sendable (ClientMsg) async -> Void,
        replyTimeout: Duration = .seconds(10)
    ) async -> DirectAttemptOutcome {
        let clock = ContinuousClock()
        let start = clock.now
        let via = bridge.bridgeDeviceID
        var rtt: (leg: Double?, relay: Double?) = (nil, nil)
        func outcome(_ result: DirectAttemptOutcome.Result) -> DirectAttemptOutcome {
            DirectAttemptOutcome(
                role: .client, attempt: number,
                elapsedSeconds: DirectAttemptOutcome.seconds(clock.now - start),
                bridgeDeviceID: via, legRTTMilliseconds: rtt.leg, relayRTTMilliseconds: rtt.relay,
                result: result)
        }
        guard mux.canAttachDirect else { return outcome(.failed(.superseded)) }

        let token = PunchWire.makeToken()
        await sendToTarget(.bridgeOffer(BridgeOffer(bridgeDeviceID: via, token: token)))
        guard let reply = await offerReplies.wait(token: token, timeout: replyTimeout) else {
            return outcome(.failed(.noAnswer))
        }
        guard reply.accepted else {
            return outcome(.failed(.declined(reply.reason ?? "refused")))
        }
        guard let channel = await bridge.open(
            targetDeviceID: targetDeviceID, token: token, timeout: replyTimeout)
        else {
            return outcome(.failed(.noGo))
        }
        guard mux.canAttachDirect else {
            channel.close()
            return outcome(.failed(.superseded))
        }
        mux.attachDirect(channel)
        guard await mux.verifyAttachedLeg() else {
            channel.close()
            return outcome(.failed(.verifyFailed))
        }
        // Choose by round-trip time (§3.5). The target follows whichever way this side goes.
        rtt = await BridgePathChoice.measure(mux)
        if BridgePathChoice.prefersRelay(legMilliseconds: rtt.leg, relayMilliseconds: rtt.relay) {
            // A lossless failback, so the target lets go of its leg in step.
            mux.failbackToRelay()
            return outcome(.failed(.slowerThanRelay))
        }
        guard mux.switchToAttachedLeg() else { return outcome(.failed(.verifyFailed)) }
        return outcome(.bridged)
    }
}
