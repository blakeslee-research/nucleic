import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// The sender-side frame cap (Canary 1025): every receiver closes a connection on a length prefix
/// over `WireFraming.maxFrameSize`, so the sender must refuse such a frame instead of writing it,
/// and say so; and any frame over 1 MiB is logged with its kind and size, rate-limited.
@Suite struct WireFramingTests {
    @Test func aSeventeenMegabyteFrameIsRefusedAndLogged() throws {
        var monitor = OutboundFrameSizeMonitor()
        let size = 17_557_024  // the 1025 heads reply
        var thrown: WireFraming.OutboundFrameTooLarge?
        do {
            _ = try monitor.admit(kind: "hydrangeaHeads", size: size)
        } catch let refused as WireFraming.OutboundFrameTooLarge {
            thrown = refused
        }
        let refused = try #require(thrown)
        #expect(refused == WireFraming.OutboundFrameTooLarge(kind: "hydrangeaHeads", size: size))
        let line = monitor.noteRefusal(refused)
        #expect(line?.contains("refused to seal hydrangeaHeads") == true)
        #expect(line?.contains("17557024 bytes") == true)
        #expect(line?.contains("\(WireFraming.maxFrameSize) byte frame cap") == true)
    }

    @Test func aOnePointFiveMegabyteFrameLogsItsSizeAndPasses() throws {
        var monitor = OutboundFrameSizeMonitor()
        let line = try monitor.admit(kind: "sessionList", size: 1_572_864)
        #expect(line == "large frame: sessionList 1572864 bytes")
    }

    @Test func framesAtOrUnderOneMiBAreNotLogged() throws {
        var monitor = OutboundFrameSizeMonitor()
        let pong = try monitor.admit(kind: "pong", size: 384)
        let atNotice = try monitor.admit(
            kind: "castCatchUp", size: WireFraming.largeFrameNoticeSize)
        // Exactly at the cap is legal: the receiver rejects only a length *over* it.
        let atCap = try monitor.admit(kind: "big", size: WireFraming.maxFrameSize)
        #expect(pong == nil)
        #expect(atNotice == nil)
        #expect(atCap != nil)
    }

    @Test func largeFrameLinesAreRateLimitedPerKind() throws {
        var monitor = OutboundFrameSizeMonitor(noticeInterval: .seconds(60))
        let t0 = ContinuousClock.now
        let size = 2 * 1024 * 1024
        let kind = "hydrangeaHeadAdvanced"
        let first = try monitor.admit(kind: kind, size: size, now: t0)
        let second = try monitor.admit(kind: kind, size: size, now: t0.advanced(by: .seconds(1)))
        let third = try monitor.admit(kind: kind, size: size, now: t0.advanced(by: .seconds(2)))
        // Another kind has its own window.
        let other = try monitor.admit(
            kind: "sessionList", size: size, now: t0.advanced(by: .seconds(2)))
        // The window lapses; the next line says how many it skipped.
        let next = try monitor.admit(kind: kind, size: size, now: t0.advanced(by: .seconds(61)))
        #expect(first != nil)
        #expect(second == nil)
        #expect(third == nil)
        #expect(other != nil)
        #expect(next == "large frame: hydrangeaHeadAdvanced \(size) bytes (2 more since the last line)")
    }

    @Test func refusalsShareTheRateLimit() {
        var monitor = OutboundFrameSizeMonitor(noticeInterval: .seconds(60))
        let t0 = ContinuousClock.now
        let refused = WireFraming.OutboundFrameTooLarge(kind: "sessionList", size: 20_000_000)
        let first = monitor.noteRefusal(refused, now: t0)
        let second = monitor.noteRefusal(refused, now: t0.advanced(by: .seconds(5)))
        let third = monitor.noteRefusal(refused, now: t0.advanced(by: .seconds(60)))
        #expect(first != nil)
        #expect(second == nil)
        #expect(third?.hasSuffix("(1 more since the last line)") == true)
    }

    /// The receive side is unchanged: the accumulator still rejects a length over the cap, which is
    /// exactly why the sender must never write one.
    @Test func theReceiverStillRejectsAnOversizeLengthPrefix() {
        let accumulator = FrameAccumulator()
        var prefix = UInt32(WireFraming.maxFrameSize + 1).bigEndian
        let bytes = withUnsafeBytes(of: &prefix) { Data($0) }
        #expect(throws: FrameAccumulator.FramingError.frameTooLarge(WireFraming.maxFrameSize + 1)) {
            try accumulator.push(bytes)
        }
    }
}
