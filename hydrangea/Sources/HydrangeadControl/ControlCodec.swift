import Foundation
import HydrangeaProtocol

/// The control protocol's bytes: each frame is a 4-byte big-endian length followed by one CBOR map
/// (the SDK's deterministic encoder: definite lengths, sorted keys, float64). No Noise layer: the
/// socket is local and the daemon authenticates the peer from the kernel's credentials.
public enum ControlCodec {
    public static func encode(_ frame: ControlRequestFrame) throws -> Data {
        try CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect).encode(frame)
    }

    public static func encode(_ frame: ControlReplyFrame) throws -> Data {
        try CBOREncoder(wireDialect: HydrangeadControlAPI.wireDialect).encode(frame)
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
