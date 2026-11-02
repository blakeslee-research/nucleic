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
    private static let project = UUID(uuidString: "3F2E1D0C-B9A8-4765-8432-10FEDCBA9876")!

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

    @Test func theFormsDifferOnlyInHowBytesAreSpelled() throws {
        let arrayTree = try CBORValue.parse(Array(CBOREncoder().encode(Nested.sample)))
        let byteTree = try CBORValue.parse(Array(Self.byteStringEncoder.encode(Nested.sample)))
        // `wrapped` is a byte string in both; with the option every other `Data` is one too.
        #expect(Self.byteStringCount(in: arrayTree) == 1)
        #expect(Self.byteStringCount(in: byteTree) == Nested.dataCount + 1)
        #expect(Self.spelledAsIntegers(byteTree) == Self.spelledAsIntegers(arrayTree))
    }

    // MARK: The decoder

    @Test func theDecoderReadsBothFormsAtEveryDepth() throws {
        let bytes = Data((0...255).map(UInt8.init))
        for encoder in [CBOREncoder(), Self.byteStringEncoder] {
            #expect(try CBORDecoder().decode(Nested.self, from: encoder.encode(Nested.sample))
                == Nested.sample)
            #expect(try CBORDecoder().decode(Data.self, from: encoder.encode(bytes)) == bytes)
            #expect(try CBORDecoder().decode(Data?.self, from: encoder.encode(Optional(bytes)))
                == bytes)
            #expect(try CBORDecoder().decode(CBORByteString.self, from: encoder.encode(bytes)).data
                == bytes)
        }
    }

    @Test func oneFrameMayMixTheForms() throws {
        struct Pair: Codable, Equatable { var a: Data; var b: Data? }
        let mixed = CBORValue.map([
            (.text("a"), .bytes([0x00, 0xff])),
            (.text("b"), .array([.unsigned(0x00), .unsigned(0xff)])),
        ]).serialized()
        #expect(
            try CBORDecoder().decode(Pair.self, from: Data(mixed))
                == Pair(a: Data([0x00, 0xff]), b: Data([0x00, 0xff])))
    }

    /// A byte string reads as its integer array wherever something other than `Data` asks, so a
    /// schema-blind reader (`JSONValue`, the `raw` event fallback) sees the same value either way.
    @Test func aByteStringDecodesWhereverItsIntegerArrayWould() throws {
        struct Blob: Codable, Equatable { var blob: Data }
        let value = Blob(blob: Data([0x00, 0x18, 0xff]))
        let fromArray = try CBORDecoder().decode(JSONValue.self, from: CBOREncoder().encode(value))
        let fromBytes = try CBORDecoder().decode(
            JSONValue.self, from: Self.byteStringEncoder.encode(value))
        let expected: JSONValue = ["blob": [0, 24, 255]]
        #expect(fromArray == expected)
        #expect(fromBytes == fromArray)
        #expect(
            try CBORDecoder().decode([UInt8].self, from: Self.byteStringEncoder.encode(value.blob))
                == [0x00, 0x18, 0xff])
        // Still not text.
        #expect(throws: DecodingError.self) {
            try CBORDecoder().decode(String.self, from: Self.byteStringEncoder.encode(value.blob))
        }
    }

    // MARK: Bulk messages

    @Test(arguments: HydrangeaWireDialect.allCases)
    func laneFramesAndBlobsRoundTripInBothForms(wireDialect: HydrangeaWireDialect) throws {
        let bytes = Data((0...255).map(UInt8.init))
        let cases: [(message: HostMsg, dataFields: Int)] = [
            (.laneFrame(LaneFrame(
                subject: .session(sessionID: SessionID(rawValue: "s1")), epoch: 2, frameSeq: 9,
                sealedOps: bytes, keyGeneration: 3, opSeqRange: 10...12,
                traceTail: Data(bytes.reversed()))), 2),
            (.hydrangeaShardData(HydrangeaBlobData(
                requestID: "r1", projectUUID: Self.project, id: "shard", blob: bytes)), 1),
            (.hydrangeaManifestData(HydrangeaBlobData(
                requestID: "r2", projectUUID: Self.project, id: "manifest", blob: bytes)), 1),
        ]
        for (message, dataFields) in cases {
            let array = try CBOREncoder(wireDialect: wireDialect).encode(message)
            let compact = try CBOREncoder(wireDialect: wireDialect, options: .dataAsByteString)
                .encode(message)
            #expect(try CBORDecoder().decode(HostMsg.self, from: array) == message)
            #expect(try CBORDecoder().decode(HostMsg.self, from: compact) == message)
            // Both heads are three bytes for 256 items; the array spends one more byte on each of
            // the 232 values from 24 up.
            #expect(array.count - compact.count == 232 * dataFields)
        }
    }

    @Test func aMebibyteOfSealedBytesCostsItsOwnSizeOnTheWire() throws {
        let (phone, host) = try Self.establishedPair()
        let payload = Self.randomBytes(count: 1 << 20, seed: 1027)
        let messages: [HostMsg] = [
            .laneFrame(LaneFrame(
                subject: .session(sessionID: SessionID(rawValue: "s1")), epoch: 1, frameSeq: 1,
                sealedOps: payload, keyGeneration: 1, opSeqRange: 1...512)),
            .hydrangeaShardData(HydrangeaBlobData(
                requestID: "r1", projectUUID: Self.project, id: "shard", blob: payload)),
        ]
        for message in messages {
            let compact = try host.seal(
                message, encoderOptions: .dataAsByteString, maxFrameSize: WireFraming.maxFrameSize)
            let legacy = try host.seal(message, maxFrameSize: WireFraming.maxFrameSize)
            #expect(Double(compact.count) <= Double(payload.count) * 1.001)
            // Uniform bytes cost (24 × 1 + 232 × 2) / 256 = 1.906 as integers: the canary's ratio.
            let ratio = Double(legacy.count) / Double(payload.count)
            #expect(ratio > 1.89 && ratio < 1.92, "integer-array ratio \(ratio)")
            // Opened in seal order, since each seal advanced the send nonce.
            #expect(try phone.open(HostMsg.self, from: compact) == message)
            #expect(try phone.open(HostMsg.self, from: legacy) == message)
        }
    }

    // MARK: The capability

    @Test func theCapabilityIsEncodedOnlyWhenSet() throws {
        let off = WireClientCapabilities(mesh: 1)
        #expect(!off.canReceiveByteStrings)
        #expect(!String(decoding: try ProtocolJSON.encode(off), as: UTF8.self)
            .contains("canReceiveByteStrings"))
        let offTree = try CBORValue.parse(Array(CBOREncoder().encode(off)))
        guard case .map(let offPairs) = offTree else {
            Issue.record("capabilities did not encode as a map")
            return
        }
        #expect(!offPairs.contains { $0.0 == .text("canReceiveByteStrings") })

        let on = WireClientCapabilities(mesh: 1, canReceiveByteStrings: true)
        let json = try ProtocolJSON.encode(on)
        #expect(String(decoding: json, as: UTF8.self).contains(#""canReceiveByteStrings":true"#))
        #expect(try ProtocolJSON.decode(WireClientCapabilities.self, from: json).canReceiveByteStrings)
        // Omitted ⇒ false: what a client that predates the bit reads as.
        #expect(
            !(try ProtocolJSON.decode(WireClientCapabilities.self, fromString: #"{"mesh":1}"#))
                .canReceiveByteStrings)
        for wireDialect in HydrangeaWireDialect.allCases {
            let hello = ClientMsg.hello(Hello(
                protocolVersion: wireDialect.rawValue, deviceID: "mac-a", deviceLabel: "Mac A",
                clientCaps: on))
            let decoded = try CBORDecoder().decode(
                ClientMsg.self, from: CBOREncoder(wireDialect: wireDialect).encode(hello))
            guard case .hello(let back) = decoded else {
                Issue.record("expected a hello")
                continue
            }
            #expect(back.clientCaps?.canReceiveByteStrings == true)
        }
    }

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

    private static func establishedPair() throws -> (phone: SecureSession, host: SecureSession) {
        let host = DeviceIdentity()
        let phone = DeviceIdentity()
        let psk = PairingPayload.freshSecret()
        let initiator = NoiseSession.makeInitiator(
            identity: phone, hostStaticKey: host.staticPublicKey, psk: psk)
        let responder = NoiseSession.makeResponder(identity: host, psk: psk)
        var turn = initiator
        var other = responder
        while !initiator.isComplete || !responder.isComplete {
            _ = try other.read(try turn.write())
            swap(&turn, &other)
        }
        return (try initiator.session(), try responder.session())
    }

    /// Deterministic stand-in for sealed bytes (SplitMix64), so a ratio never flakes.
    private static func randomBytes(count: Int, seed: UInt64) -> Data {
        var state = seed
        var out = Data(capacity: count)
        while out.count < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            var word = (z ^ (z >> 31)).littleEndian
            withUnsafeBytes(of: &word) { out.append(contentsOf: $0.prefix(count - out.count)) }
        }
        return out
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
