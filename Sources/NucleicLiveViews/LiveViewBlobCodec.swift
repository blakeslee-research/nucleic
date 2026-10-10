import Foundation
import HydrangeaProtocol
#if canImport(Compression)
import Compression
#endif

/// How a Nucleic view frame carries its payload (docs/REMOTE_LIVE_VIEWS.md §5.2): a small
/// human-readable `body` header naming what the frame is, and the bulk in `blob` as compact CBOR
/// (or raw bytes), deflated when that pays.
///
/// The header is `{"kind": String, "z": 1?, "n": Int?}` — `z` marks a deflated blob and `n` is
/// its inflated length, which is what lets the receiver size its buffer and refuse a bomb.
public enum LiveViewBlobCodec {
    /// Blobs smaller than this are never deflated: the saving can't cover the header.
    public static let deflateThreshold = 1024
    /// Deflate is kept only when it saves at least this fraction of the blob.
    public static let minimumSaving = 0.10
    /// The most a deflated blob may claim to inflate to. Above every legitimate payload (a
    /// shell snapshot of 1000 rows is well under a megabyte) and below anything that hurts.
    public static let maxInflatedBytes = 16 * 1024 * 1024

    /// Whether this platform can deflate and inflate. A viewer that can't says so in its params,
    /// and a producer that can't simply never sets `z`, so both sides degrade to raw blobs.
    public static var canDeflate: Bool {
        #if canImport(Compression)
        return true
        #else
        return false
        #endif
    }

    /// One decoded frame payload.
    public struct Unpacked: Sendable, Equatable {
        public let kind: String
        public let blob: Data
    }

    /// `value` as a CBOR blob under a `kind` header, deflated when `deflate` is set and it pays.
    public static func pack<Value: Encodable>(
        _ value: Value, kind: String, deflate: Bool
    ) throws -> (body: JSONValue, blob: Data) {
        pack(bytes: try CBOREncoder().encode(value), kind: kind, deflate: deflate)
    }

    /// Raw `bytes` under a `kind` header, deflated when `deflate` is set and it pays.
    public static func pack(
        bytes: Data, kind: String, deflate: Bool
    ) -> (body: JSONValue, blob: Data) {
        if deflate, bytes.count >= deflateThreshold, let packed = Self.deflate(bytes) {
            return (
                .object([
                    "kind": .string(kind), "z": .number(1), "n": .number(Double(bytes.count)),
                ]),
                packed)
        }
        return (.object(["kind": .string(kind)]), bytes)
    }

    /// The header's kind and the inflated blob. Throws on a missing kind, a deflated blob this
    /// platform can't inflate, or one that doesn't inflate to exactly its declared length.
    public static func unpack(body: JSONValue, blob: Data?) throws -> Unpacked {
        guard let kind = body.objectValue?["kind"]?.stringValue else {
            throw LiveViewPayloadError.malformed("frame has no kind")
        }
        let blob = blob ?? Data()
        guard body.objectValue?["z"]?.intValue == 1 else { return Unpacked(kind: kind, blob: blob) }
        guard let length = body.objectValue?["n"]?.intValue, length >= 0,
            length <= maxInflatedBytes
        else { throw LiveViewPayloadError.malformed("deflated frame has no usable length") }
        guard let inflated = inflate(blob, length: length) else {
            throw LiveViewPayloadError.malformed("deflated frame did not inflate")
        }
        return Unpacked(kind: kind, blob: inflated)
    }

    /// Decode a CBOR blob that `pack(_:kind:deflate:)` produced.
    public static func decode<Value: Decodable>(
        _ type: Value.Type = Value.self, from unpacked: Unpacked
    ) throws -> Value {
        try CBORDecoder().decode(type, from: unpacked.blob)
    }

    // MARK: - Deflate

    /// Raw DEFLATE, or nil when it doesn't save `minimumSaving` (or the platform can't). The
    /// output buffer is sized to the largest acceptable result, so "didn't pay" is just "didn't
    /// fit" and costs no second pass.
    static func deflate(_ data: Data) -> Data? {
        #if canImport(Compression)
        let limit = Int(Double(data.count) * (1 - minimumSaving))
        guard limit > 0 else { return nil }
        var output = Data(count: limit)
        let written = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, limit,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.count = written
        return output
        #else
        return nil
        #endif
    }

    static func inflate(_ data: Data, length: Int) -> Data? {
        if length == 0 { return Data() }
        #if canImport(Compression)
        guard !data.isEmpty else { return nil }
        // One spare byte, so a blob that inflates *past* its declared length is caught rather
        // than silently cut to fit.
        var output = Data(count: length + 1)
        let written = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, length + 1,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == length else { return nil }
        output.count = length
        return output
        #else
        return nil
        #endif
    }
}

public enum LiveViewPayloadError: Error, Equatable, Sendable {
    case malformed(String)
}
