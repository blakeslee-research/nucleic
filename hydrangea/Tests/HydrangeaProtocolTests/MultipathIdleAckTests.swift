import Foundation
import Testing

@testable import HydrangeaProtocol

/// The receiver's ACK triggers on the direct leg (OPT-0.1a). Before, the receiver acknowledged only
/// every 32nd inbound frame: one to 31 frames followed by silence were never acknowledged (the
/// sender's watchdog failed the leg back after 15 s), and 2 MiB frames filled the sender's 8 MiB
/// retransmit buffer long before 32 frames. Now an ACK also goes out at 256 KiB of unacknowledged
/// inbound bytes and 200 ms after the first unacknowledged frame; the 32-frame rule stays.
///
/// The muxes run over the in-memory pipes of `MultipathChannelTests`; `outboundBacklogBytes` on the
/// sender is the retransmit buffer (the pipes hold nothing), so "acked" reads as "drained to 0".
@Suite struct MultipathIdleAckTests {
    private let key = MultipathFrameChannel.bindingKey(handshakeHash: Data(repeating: 7, count: 32))

    /// A relay leg whose outbound frames can be held back: models the SWITCH marker still being on
    /// the wire while the peer's first direct frames have already arrived.
    private final class HoldableRelay: FrameChannel, @unchecked Sendable {
        private let inner: MultipathChannelTests.PipeChannel
        private let lock = NSLock()
        private var holding = false
        private var held: [Data] = []

        init(_ inner: MultipathChannelTests.PipeChannel) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { inner.transport }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func close() { inner.close() }

        func hold() { lock.withLock { holding = true } }

        func release() {
            let frames: [Data] = lock.withLock {
                holding = false
                defer { held.removeAll() }
                return held
            }
            for frame in frames { inner.send(frame) }
        }

        func send(_ frame: Data) {
            let forward: Bool = lock.withLock {
                if holding {
                    held.append(frame)
                    return false
                }
                return true
            }
            if forward { inner.send(frame) }
        }
    }

    private struct Pair {
        let a: MultipathFrameChannel
        let b: MultipathFrameChannel
        let received: MultipathChannelTests.FrameLog
        let holdA: HoldableRelay
    }

    private func frames(count: Int, size: Int) -> [Data] {
        (0..<count).map { i in Data(repeating: UInt8(truncatingIfNeeded: i), count: size) }
    }

    private func poll(
        _ timeout: Duration, until condition: @Sendable () async -> Bool
    ) async -> Duration? {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < timeout {
            if await condition() { return clock.now - start }
            try? await clock.sleep(for: .milliseconds(5))
        }
        return await condition() ? clock.now - start : nil
    }

    /// A↔B over relay + direct pipes, A sending. `tune` runs on both muxes before the direct leg is
    /// attached (the timing knobs are set-before-attach). With `holdSwitch`, A's SWITCH marker stays
    /// on A's relay until the test calls `holdA.release()`, and `verifyAndSwitch` still completes.
    private func upgradedPair(
        holdSwitch: Bool = false,
        tune: (MultipathFrameChannel, MultipathFrameChannel) -> Void = { _, _ in }
    ) async throws -> Pair {
        let (relayA, relayB) = MultipathChannelTests.PipeChannel.pair(transport: .relay)
        let holdA = HoldableRelay(relayA)
        let a = MultipathFrameChannel(primary: holdA)
        let b = MultipathFrameChannel(primary: relayB)
        a.arm(bindingKey: key)
        b.arm(bindingKey: key)
        tune(a, b)

        let received = MultipathChannelTests.FrameLog()
        Task { for await frame in b.frames() { await received.append(frame) } }
        Task { for await _ in a.frames() {} }

        let (directA, directB) = MultipathChannelTests.PipeChannel.pair(transport: .direct)
        a.attachDirect(directA)
        b.attachDirect(directB)
        if holdSwitch { holdA.hold() }
        async let aSwitched = a.verifyAndSwitch(timeout: .seconds(3))
        async let bSwitched = b.verifyAndSwitch(timeout: .seconds(3))
        let (sa, sb) = await (aSwitched, bSwitched)
        try #require(sa && sb)
        return Pair(a: a, b: b, received: received, holdA: holdA)
    }

    // MARK: Delayed ACK

    @Test func oneFrameThenSilenceIsAckedWithinTheDelay() async throws {
        let pair = try await upgradedPair()
        #expect(pair.b.delayedAckInterval == .milliseconds(200))

        pair.a.send(Data("only-frame".utf8))
        // Due after 200 ms; the bound only absorbs a loaded machine. Before the fix nothing ever acknowledged it.
        let elapsed = await poll(.seconds(5)) { (pair.a.outboundBacklogBytes ?? 0) == 0 }
        #expect(elapsed != nil, "a single frame followed by silence was never acknowledged")
        #expect(await pair.received.frames.count == 1)
    }

    @Test func oneFrameThenSilenceDoesNotFailBack() async throws {
        // The sender's watchdog, shortened: polls every 100 ms, fails back after 3 s unacked (the ACK is due after 200 ms; the margin absorbs a loaded machine).
        let pair = try await upgradedPair { a, _ in
            a.watchdogPollInterval = .milliseconds(100)
            a.ackStarvationLimit = .seconds(3)
        }
        pair.a.send(Data("only-frame".utf8))
        try await Task.sleep(for: .milliseconds(4500))
        #expect(pair.a.activePath == .direct, "unacked idle frame made the watchdog fail the leg back")
        #expect(await pair.received.frames.count == 1)
    }

    // MARK: Byte threshold

    @Test func byteThresholdAcksBeforeThirtyTwoFrames() async throws {
        // Timer pushed out of reach: only the byte threshold can acknowledge here.
        let pair = try await upgradedPair { _, b in b.delayedAckInterval = .seconds(120) }
        pair.a.send(Data(repeating: 0xAB, count: MultipathFrameChannel.ackByteThreshold))
        let elapsed = await poll(.seconds(5)) { (pair.a.outboundBacklogBytes ?? 0) == 0 }
        #expect(elapsed != nil, "256 KiB of unacknowledged inbound bytes did not trigger an ACK")
    }

    @Test func tenMiBOfTwoMiBFramesStaysOnTheDirectLeg() async throws {
        let pair = try await upgradedPair()
        let size = 2 * 1024 * 1024
        for (index, frame) in frames(count: 5, size: size).enumerated() {
            pair.a.send(frame)
            let arrived = await poll(.seconds(5)) { await pair.received.frames.count == index + 1 }
            #expect(arrived != nil)
            // Each frame is acknowledged by the byte threshold before the next goes out, so the
            // retransmit buffer never reaches its 8 MiB cap (before: 5 × 2 MiB = 10 MiB tripped it).
            let acked = await poll(.seconds(5)) { (pair.a.outboundBacklogBytes ?? 0) == 0 }
            #expect(acked != nil, "frame \(index) was not acknowledged")
        }
        #expect(pair.a.activePath == .direct)
        #expect(await pair.received.frames.count == 5)
    }

    // MARK: The 32-frame rule

    @Test func thirtyTwoFrameRuleIsKept() async throws {
        // Timer out of reach, frames far below the byte threshold: only the count can acknowledge.
        let pair = try await upgradedPair { _, b in b.delayedAckInterval = .seconds(120) }
        for i in 0..<31 { pair.a.send(Data("f\(i)".utf8)) }
        _ = await poll(.seconds(5)) { await pair.received.frames.count == 31 }
        try await Task.sleep(for: .milliseconds(300))
        #expect((pair.a.outboundBacklogBytes ?? 0) > 0, "31 frames were acknowledged early")

        pair.a.send(Data("f31".utf8))
        let elapsed = await poll(.seconds(5)) { (pair.a.outboundBacklogBytes ?? 0) == 0 }
        #expect(elapsed != nil, "the 32nd frame did not trigger the count-based ACK")
    }

    // MARK: Frames released at the SWITCH marker

    @Test func framesHeldUntilTheSwitchMarkerAreAckedToo() async throws {
        let pair = try await upgradedPair(holdSwitch: true)
        // A's SWITCH marker is still on the wire: B buffers these direct frames unreleased.
        pair.a.send(Data("early-1".utf8))
        pair.a.send(Data("early-2".utf8))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pair.received.frames.isEmpty)

        pair.holdA.release()
        let delivered = await poll(.seconds(5)) { await pair.received.frames.count == 2 }
        #expect(delivered != nil)
        // Released frames were never counted before; with the timer they are acknowledged.
        let acked = await poll(.seconds(5)) { (pair.a.outboundBacklogBytes ?? 0) == 0 }
        #expect(acked != nil, "frames released at the SWITCH marker were never acknowledged")
    }
}
