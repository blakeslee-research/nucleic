import Foundation
import HydrangeaProtocol

/// The control protocol's bytes: each frame is a 4-byte big-endian length followed by one CBOR map
/// (the SDK's deterministic encoder: definite lengths, sorted keys, float64). No Noise layer: the
/// socket is local and the daemon authenticates the peer from the kernel's credentials.
public enum ControlCodec {
    public static func encode(_ frame: ControlRequestFrame) throws -> Data {
        try CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect).encode(frame)
    }

    /// A `sessionEvents` reply has its events' display content bounded, and an `approvals` reply
    /// leaves out approvals too deep to offer unaltered (`HostMsg.boundingDisplayContent` explains
    /// both): one deep tool result used to make the whole reply unencodable, and the listener
    /// drops a reply it cannot encode. This reply is the deepest carrier of free-form content
    /// (`JSONValue.displayNestingLimit`). Ordinary replies are measured, not copied.
    public static func encode(_ frame: ControlReplyFrame) throws -> Data {
        try CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect)
            .encode(boundingDisplayContent(of: frame))
    }

    static func boundingDisplayContent(of frame: ControlReplyFrame) -> ControlReplyFrame {
        switch frame.reply {
        case .sessionEvents(let body):
            var report = DisplayContentReport()
            var events: [ControlSessionEvent]?
            for index in body.events.indices {
                let before = report
                let bounded = body.events[index].event.boundingDisplayContent(report: &report)
                guard report != before else { continue }
                if events == nil { events = body.events }
                events![index].event = bounded
            }
            guard let events else { return frame }
            var bounded = body
            bounded.events = events
            var out = frame
            out.reply = .sessionEvents(bounded)
            return out
        case .approvals(let body):
            guard body.approvals.contains(where: { $0.isTooDeepToOffer() }) else { return frame }
            var offered = body
            offered.approvals.removeAll { $0.isTooDeepToOffer() }
            var out = frame
            out.reply = .approvals(offered)
            return out
        default:
            return frame
        }
    }

    public static func decodeRequest(_ payload: Data) throws -> ControlRequestFrame {
        try CBORDecoder().decode(ControlRequestFrame.self, from: payload)
    }

    public static func decodeReply(_ payload: Data) throws -> ControlReplyFrame {
        try CBORDecoder().decode(ControlReplyFrame.self, from: payload)
    }

    /// The length-prefixed form a frame travels in.
    public static func framed(_ payload: Data) -> Data { WireFraming.frame(payload) }

    /// The `id` of a frame whose body did not decode, so the daemon can still answer `malformed`
    /// against the right request.
    public static func peekID(_ payload: Data) -> UInt64? {
        (try? CBORDecoder().decode(Header.self, from: payload))?.id
    }

    private struct Header: Decodable {
        var id: UInt64?
    }

    /// A reassembler for the stream, capped at ``HydrangeadControlAPI/maxFrameSize``.
    public static func accumulator() -> FrameAccumulator {
        FrameAccumulator(maxFrameSize: HydrangeadControlAPI.maxFrameSize)
    }
}
