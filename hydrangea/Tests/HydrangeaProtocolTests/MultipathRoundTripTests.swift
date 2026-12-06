import Foundation
import Testing

@testable import HydrangeaProtocol

/// Bridged direct, B3 (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.5): the mux's round-trip probes, the
/// bridged-or-relay rule, the target following the client's switch, and a failback toward a
/// peer that already let go of its leg.
@Suite struct MultipathRoundTripTests {
    /// An ordered pipe end that delivers each frame `delay` after it was sent (order kept).
    final class DelayedPipe: FrameChannel, @unchecked Sendable {
        private let hint: SyncTransportHint?
        private let delay: Duration
        private weak var peer: DelayedPipe?
        private let lock = NSLock()
        private var continuation: AsyncStream<Data>.Continuation?
        private let stream: AsyncStream<Data>
        private var finished = false
        private let outbox: AsyncStream<(ContinuousClock.Instant, Data)>.Continuation
        private let pump: Task<Void, Never>

        init(transport: SyncTransportHint?, delay: Duration) {
            hint = transport
            self.delay = delay
            var c: AsyncStream<Data>.Continuation?
            stream = AsyncStream { c = $0 }
            continuation = c
            let (queue, outbox) = AsyncStream<(ContinuousClock.Instant, Data)>.makeStream()
            self.outbox = outbox
            let box = WeakBox()
            pump = Task {
                for await (due, frame) in queue {
                    try? await ContinuousClock().sleep(until: due)
                    box.value?.peer?.deliver(frame)
                }
            }
            box.value = self
        }

        private final class WeakBox: @unchecked Sendable { weak var value: DelayedPipe? }

        static func pair(transport: SyncTransportHint?, delay: Duration = .zero) -> (DelayedPipe, DelayedPipe) {
            let a = DelayedPipe(transport: transport, delay: delay)
            let b = DelayedPipe(transport: transport, delay: delay)
            a.peer = b
            b.peer = a
            return (a, b)
        }

        var peerDescription: String { "delayed" }
        var transport: SyncTransportHint? { hint }
        func frames() -> AsyncStream<Data> { stream }
        func send(_ frame: Data) { outbox.yield((ContinuousClock.now + delay, frame)) }

        fileprivate func deliver(_ frame: Data) {
            lock.withLock { if !finished { continuation?.yield(frame) } }
        }

        func close() {
            finish()
            peer?.finish()
        }

        private func finish() {
            let c: AsyncStream<Data>.Continuation? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                return continuation
            }
            c?.finish()
        }
    }

    actor FrameLog {
        private(set) var frames: [Data] = []
        func append(_ frame: Data) { frames.append(frame) }
    }

    private func collect(_ mux: MultipathFrameChannel) -> FrameLog {
        let log = FrameLog()
        Task { for await frame in mux.frames() { await log.append(frame) } }
        return log
    }

    private func waitFor(_ log: FrameLog, count: Int, timeout: Duration = .seconds(5)) async -> [Data] {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            let frames = await log.frames
            if frames.count >= count { return frames }
            try? await clock.sleep(for: .milliseconds(10))
        }
        return await log.frames
    }

    private func frame(_ i: Int) -> Data { Data("frame-\(i)".utf8) }

    private let key = MultipathFrameChannel.bindingKey(handshakeHash: Data(repeating: 3, count: 32))

    /// Client and target muxes over a relay pipe, each with a leg attached (not switched).
    private func pairWithAttachedLeg(legDelay: Duration) -> (
        client: MultipathFrameChannel, target: MultipathFrameChannel,
        clientLog: FrameLog, targetLog: FrameLog
    ) {
        let (relayC, relayT) = DelayedPipe.pair(transport: .relay)
        let client = MultipathFrameChannel(primary: relayC)
        let target = MultipathFrameChannel(primary: relayT)
        client.arm(bindingKey: key)
        target.arm(bindingKey: key)
        let clientLog = collect(client)
        let targetLog = collect(target)
        let (legC, legT) = DelayedPipe.pair(transport: .direct, delay: legDelay)
        client.attachDirect(legC)
        target.attachDirect(legT)
        target.followPeerSwitch()
        return (client, target, clientLog, targetLog)
    }

    @Test func theChoiceKeepsTheBridgeUnlessItIsClearlySlower() {
        #expect(!BridgePathChoice.prefersRelay(legMilliseconds: 40, relayMilliseconds: 30))
        #expect(!BridgePathChoice.prefersRelay(legMilliseconds: 50, relayMilliseconds: 30)) // 30*1.2+15 = 51
        #expect(BridgePathChoice.prefersRelay(legMilliseconds: 52, relayMilliseconds: 30))
        #expect(!BridgePathChoice.prefersRelay(legMilliseconds: 500, relayMilliseconds: nil))
        #expect(BridgePathChoice.prefersRelay(legMilliseconds: nil, relayMilliseconds: 30))
        #expect(BridgePathChoice.median([5, 1, 9]) == 5)
        #expect(BridgePathChoice.median([]) == nil)
    }

    @Test func roundTripsAreMeasuredOnBothLegs() async {
        let (client, target, _, _) = pairWithAttachedLeg(legDelay: .milliseconds(30))
        defer { client.close(); target.close() }
        let leg = await client.measureRoundTrip(on: .attached)
        let relay = await client.measureRoundTrip(on: .relay)
        #expect(leg != nil && relay != nil)
        // 30 ms each way is a floor; no upper bound, since a loaded run inflates both legs.
        if let leg { #expect(leg >= .milliseconds(55)) }
    }

    @Test func theTargetFollowsTheClientsSwitchAndFramesStayInOrder() async throws {
        let (client, target, clientLog, targetLog) = pairWithAttachedLeg(legDelay: .zero)
        defer { client.close(); target.close() }
        client.send(frame(1))
        target.send(frame(101))
        try #require(await client.verifyAttachedLeg(timeout: .seconds(3)))
        #expect(target.activePath == .relay) // the target does not decide
        #expect(client.switchToAttachedLeg())
        client.send(frame(2))
        // The client's SWITCH reaches the target over the relay; it then moves its own outbound.
        let deadline = ContinuousClock.now + .seconds(3)
        while target.activePath != .direct, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(target.activePath == .direct)
        target.send(frame(102))
        #expect(await waitFor(targetLog, count: 2) == [frame(1), frame(2)])
        #expect(await waitFor(clientLog, count: 2) == [frame(101), frame(102)])
    }

    @Test func aSlowLegLosesToTheRelayAndTheSessionStaysWhole() async throws {
        let (client, target, _, targetLog) = pairWithAttachedLeg(legDelay: .milliseconds(60))
        defer { client.close(); target.close() }
        client.send(frame(1))
        try #require(await client.verifyAttachedLeg(timeout: .seconds(3)))
        let rtt = await BridgePathChoice.measure(client)
        #expect(BridgePathChoice.prefersRelay(legMilliseconds: rtt.leg, relayMilliseconds: rtt.relay))
        client.failbackToRelay()
        client.send(frame(2))
        #expect(await waitFor(targetLog, count: 2) == [frame(1), frame(2)])
        let deadline = ContinuousClock.now + .seconds(3)
        while client.canAttachDirect == false || target.canAttachDirect == false,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(client.activePath == .relay && target.activePath == .relay)
        #expect(!client.isClosed && !target.isClosed)
    }

    /// The target fails back a leg the client never attached (or already dropped): the client
    /// answers at once, so the session does not wait out the 10 s RESYNC budget and close.
    @Test func aFailbackTowardAPeerWithoutTheLegCompletes() async throws {
        let (relayC, relayT) = DelayedPipe.pair(transport: .relay)
        let client = MultipathFrameChannel(primary: relayC)
        let target = MultipathFrameChannel(primary: relayT)
        client.arm(bindingKey: key)
        target.arm(bindingKey: key)
        let clientLog = collect(client)
        _ = collect(target)
        defer { client.close(); target.close() }
        let (_, legT) = DelayedPipe.pair(transport: .direct)
        target.attachDirect(legT)
        target.failbackToRelay()
        target.send(frame(7))
        #expect(await waitFor(clientLog, count: 1, timeout: .seconds(3)) == [frame(7)])
        // The exchange completes well inside the 10 s RESYNC budget that used to close the
        // session: the target is back on the relay, open, and able to take a new leg.
        let deadline = ContinuousClock.now + .seconds(5)
        while !target.canAttachDirect, !target.isClosed, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!target.isClosed)
        #expect(target.canAttachDirect)
    }
}
