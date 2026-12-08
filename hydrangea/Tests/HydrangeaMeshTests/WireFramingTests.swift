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

}
