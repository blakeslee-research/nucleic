import Foundation
import Testing

@testable import HydrangeaProtocol

/// `CBOREncoder.Options.dataAsByteString`, negotiated by `WireClientCapabilities
/// .canReceiveByteStrings`, and the decoder that reads both forms. Foundation encodes `Data` as an
/// unkeyed container of `UInt8`, which CBOR writes at one byte for 0...23 and two above: canary
/// 1027 put 2,796,879 sealed lane bytes on the wire as 5,331,818 (1.906×). As a byte string `Data`
/// costs its own size. With the option off the encoder writes today's bytes, which the
/// protocol-abi corpus pins; `CBORByteStringCorpusTests` pins both forms.
@Suite struct CBORBulkByteStringTests {
    private static let byteStringEncoder = CBOREncoder(options: .dataAsByteString)

    // MARK: The option

    @Test func theOptionOffKeepsTheIntegerArrayAndOnWritesAByteString() throws {
        let bytes = Data([0x00, 0x17, 0x18, 0xff])
        #expect(CBOREncoder().options.isEmpty)
        #expect(try CBOREncoder().encode(bytes) == Data([0x84, 0x00, 0x17, 0x18, 0x18, 0x18, 0xff]))
        #expect(try CBOREncoder(options: []).encode(bytes) == CBOREncoder().encode(bytes))
        #expect(try Self.byteStringEncoder.encode(bytes) == Data([0x44, 0x00, 0x17, 0x18, 0xff]))
        #expect(try CBOREncoder().encode(Data()) == Data([0x80]))
        #expect(try Self.byteStringEncoder.encode(Data()) == Data([0x40]))
        // The per-field wrapper is a byte string with or without the option.
        #expect(
            try Self.byteStringEncoder.encode(CBORByteString(bytes))
                == CBOREncoder().encode(CBORByteString(bytes)))
    }

    // MARK: The decoder

    // MARK: Bulk messages

    // MARK: The capability

    // MARK: The protocol-abi corpus

    /// Off, the option is today's encoder: every checked-in protocol-abi vector re-encodes to its
    /// own bytes. On, every message kind of both dialects survives the byte-string form, which is
    /// never longer. `ProtocolABIFixtureTests` stays the corpus gate; this is the option's half.
    @Test(arguments: HydrangeaWireDialect.allCases)
    func everyProtocolABIVectorRoundTripsInBothForms(wireDialect: HydrangeaWireDialect) throws {
        let root = Self.packageRoot.appendingPathComponent(
            "fixtures/protocol-abi/v\(wireDialect.rawValue)", isDirectory: true)
        let client = try Self.replay(
            ClientMsg.self, root.appendingPathComponent("client"), wireDialect: wireDialect)
        let host = try Self.replay(
            HostMsg.self, root.appendingPathComponent("host"), wireDialect: wireDialect)
        // The per-kind counts are pinned by `ProtocolABIFixtureTests`; here the corpus must replay.
        #expect(client > 0)
        #expect(host > 0)
    }

    /// Returns how many vectors it replayed.
    private static func replay<T: Codable & Equatable>(
        _ type: T.Type, _ directory: URL, wireDialect: HydrangeaWireDialect
    ) throws -> Int {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".cbor.hex") }
            .sorted()
        for name in names {
            let hex = try String(
                contentsOf: directory.appendingPathComponent(name), encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let vector = Data(hex: hex)
            let message = try CBORDecoder().decode(T.self, from: vector)
            let reencoded = try CBOREncoder(wireDialect: wireDialect, options: []).encode(message)
            #expect(reencoded == vector, "option-off drift for \(directory.lastPathComponent)/\(name)")
            let compact = try CBOREncoder(wireDialect: wireDialect, options: .dataAsByteString)
                .encode(message)
            #expect(compact.count <= vector.count, "byte-string form grew \(name)")
            #expect(
                try CBORDecoder().decode(T.self, from: compact) == message,
                "byte-string round trip failed for \(directory.lastPathComponent)/\(name)")
        }
        return names.count
    }

    // MARK: Helpers

    private static let packageRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // HydrangeaProtocolTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root

    /// `Data` everywhere the synthesized coders put it: top-level, empty, optional (present,
    /// absent, and nil in a list), in lists and dictionaries, in a recursive child, and as an enum
    /// payload. `wrapped` is the per-field wrapper, a byte string with or without the option.
    private struct Nested: Codable, Equatable {
        enum Payload: Codable, Equatable {
            case blob(Data)
            case empty
        }

        struct Leaf: Codable, Equatable {
            var bytes: Data
            var children: [Leaf]
        }

        var bytes: Data
        var empty: Data
        var optional: Data?
        var absent: Data?
        var list: [Data]
        var optionals: [Data?]
        var byName: [String: Data]
        var leaf: Leaf
        var payloads: [Payload]
        var wrapped: CBORByteString

        static let sample = Nested(
            bytes: Data([0x00, 0x17, 0x18, 0xff]),
            empty: Data(),
            optional: Data([0x80]),
            absent: nil,
            list: [Data([0x01]), Data([0xfe, 0xed])],
            optionals: [Data([0x2a]), nil],
            byName: ["a": Data([0x61]), "b": Data([0x62, 0x63])],
            leaf: Leaf(
                bytes: Data([0x10]),
                children: [Leaf(bytes: Data([0xc0, 0xde]), children: [])]),
            payloads: [.blob(Data([0x99])), .empty],
            wrapped: CBORByteString(Data([0x77])))

        /// The `Data` values in `sample`, `wrapped` aside.
        static let dataCount = 11
    }

    private static func byteStringCount(in value: CBORValue) -> Int {
        switch value {
        case .bytes: return 1
        case .array(let items): return items.reduce(0) { $0 + byteStringCount(in: $1) }
        case .map(let pairs):
            return pairs.reduce(0) { $0 + byteStringCount(in: $1.0) + byteStringCount(in: $1.1) }
        default: return 0
        }
    }

    /// `value` with every byte string spelled as `Data`'s integer array.
    private static func spelledAsIntegers(_ value: CBORValue) -> CBORValue {
        switch value {
        case .bytes(let bytes): return .array(bytes.map { .unsigned(UInt64($0)) })
        case .array(let items): return .array(items.map(spelledAsIntegers))
        case .map(let pairs):
            return .map(pairs.map { (spelledAsIntegers($0.0), spelledAsIntegers($0.1)) })
        default: return value
        }
    }

}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for scalar in hex.utf8 {
            let nibble: UInt8
            switch scalar {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): nibble = scalar - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): nibble = scalar - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): nibble = scalar - UInt8(ascii: "A") + 10
            default: continue
            }
            if let h = high {
                bytes.append(h << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        self.init(bytes)
    }
}
