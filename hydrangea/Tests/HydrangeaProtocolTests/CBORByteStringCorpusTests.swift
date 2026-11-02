import Foundation
import Testing

@testable import HydrangeaProtocol

/// Golden vectors for the two CBOR spellings of `Data`: `Data`'s integer array (the default, and
/// what protocol-abi pins) and the byte string `CBOREncoder.Options.dataAsByteString` writes for a
/// peer that advertised `canReceiveByteStrings`. Each vector pins both spellings byte for byte
/// beside the `ProtocolJSON` form of the value they both carry, in
/// `hydrangea/fixtures/cbor-bytestring/v1/`. Regenerate after an intentional change from the
/// `hydrangea/` package root:
///
///     HYDRANGEA_UPDATE_CBOR_BYTESTRING_FIXTURES=1 swift test --filter CBORByteStringCorpusTests
@Suite struct CBORByteStringCorpusTests {
    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // HydrangeaProtocolTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root
        .appendingPathComponent("fixtures/cbor-bytestring/v1", isDirectory: true)

    private static let uuid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private static let date = Date(timeIntervalSinceReferenceDate: 1234.5)
    /// Values on both sides of 24, where the integer array starts spending two bytes per byte.
    private static let bytes = Data([0x00, 0x17, 0x18, 0x7f, 0x80, 0xff])

    private static let laneFrame = LaneFrame(
        subject: .session(sessionID: SessionID(rawValue: "session-1")), epoch: 1, frameSeq: 3,
        ownerGeneration: 2, sealedOps: bytes, keyGeneration: 2, opSeqRange: 5...7,
        traceTail: Data([0x7b, 0x7d]))

    private static let blob = HydrangeaBlobData(
        requestID: "request-1", projectUUID: uuid, id: "blob-1", blob: bytes)

    private static let roster = MeshRosterPush(
        members: [MeshMember(
            deviceID: "mac-b", label: "Mac B", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: Data((0..<32).map { UInt8($0 * 8) }),
            signingPublicKey: Data((0..<32).map { UInt8(255 - $0) }),
            pairedAt: date)],
        tombstones: [MeshTombstone(deviceID: "mac-c", revokedAt: date)])

    /// `Data` in every position the synthesized coders put it. The README spells it out for a
    /// decoder in another language.
    private struct ByteShapes: Codable, Equatable {
        struct Inner: Codable, Equatable {
            var bytes: Data
            var optional: Data?
        }

        var bytes: Data
        var empty: Data
        var optional: Data?
        var absent: Data?
        var list: [Data]
        var optionals: [Data?]
        var byName: [String: Data]
        var inner: Inner
        var inners: [Inner]
    }

    private static let shapes = ByteShapes(
        bytes: Data([0x00, 0x17, 0x18, 0xff]),
        empty: Data(),
        optional: Data([0x18]),
        absent: nil,
        list: [Data([0x01]), Data([0xfe, 0xed])],
        optionals: [Data([0x2a]), nil],
        byName: ["a": Data([0x61]), "b": Data([0x62, 0x63])],
        inner: ByteShapes.Inner(bytes: Data([0x10, 0x20]), optional: nil),
        inners: [ByteShapes.Inner(bytes: Data([0xc0]), optional: Data([0xde]))])

    private struct Vector {
        let name: String
        let json: Data
        let integerArray: Data
        let byteString: Data
        /// `Data` values, which only the byte-string spelling writes as byte strings.
        let dataCount: Int
        /// `CBORByteString` values, byte strings in both spellings.
        let wrapperCount: Int
        let decodesBack: (Data) throws -> Bool
    }

    private static func vector<T: Codable & Equatable>(
        _ name: String, _ value: T, wireDialect: HydrangeaWireDialect = .v1,
        dataCount: Int, wrapperCount: Int = 0
    ) throws -> Vector {
        Vector(
            name: name,
            json: try ProtocolJSON.encode(value, wireDialect: wireDialect),
            integerArray: try CBOREncoder(wireDialect: wireDialect).encode(value),
            byteString: try CBOREncoder(wireDialect: wireDialect, options: .dataAsByteString)
                .encode(value),
            dataCount: dataCount, wrapperCount: wrapperCount,
            decodesBack: { try CBORDecoder().decode(T.self, from: $0) == value })
    }

    private static func vectors() throws -> [Vector] {
        [
            try vector("lane-frame", laneFrame, dataCount: 2),
            try vector("lane-frame-host-msg", HostMsg.laneFrame(laneFrame), dataCount: 2),
            try vector("blob-data", blob, dataCount: 1),
            try vector(
                "shard-data-host-msg-v1", HostMsg.hydrangeaShardData(blob), wireDialect: .v1,
                dataCount: 1),
            try vector(
                "shard-data-host-msg-v2", HostMsg.hydrangeaShardData(blob), wireDialect: .v2,
                dataCount: 1),
            try vector("mesh-roster", roster, dataCount: 2),
            try vector("nested-shapes", shapes, dataCount: 11),
            try vector("top-level-data", Data([0x00, 0x17, 0x18, 0xff]), dataCount: 1),
            try vector(
                "byte-string-wrapper", CBORByteString(Data([0x00, 0x17, 0x18, 0xff])),
                dataCount: 0, wrapperCount: 1),
        ]
    }

    @Test func bothSpellingsMatchTheirFixturesByteForByte() throws {
        let vectors = try Self.vectors()
        let directory = Self.fixtureDirectory
        // Explicit opt-in updater for an intentional change; the checked-in files stay the oracle.
        if ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_CBOR_BYTESTRING_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for vector in vectors {
                try vector.json.write(
                    to: directory.appendingPathComponent("\(vector.name).json"), options: .atomic)
                try Data((vector.integerArray.hexString + "\n").utf8).write(
                    to: directory.appendingPathComponent("\(vector.name).integer-array.cbor.hex"),
                    options: .atomic)
                try Data((vector.byteString.hexString + "\n").utf8).write(
                    to: directory.appendingPathComponent("\(vector.name).byte-string.cbor.hex"),
                    options: .atomic)
            }
        }

        for vector in vectors {
            let json = try Data(
                contentsOf: directory.appendingPathComponent("\(vector.name).json"))
            let integerArray = try Self.hex(
                directory.appendingPathComponent("\(vector.name).integer-array.cbor.hex"))
            let byteString = try Self.hex(
                directory.appendingPathComponent("\(vector.name).byte-string.cbor.hex"))
            #expect(vector.json == json, "JSON fixture drift for \(vector.name)")
            #expect(
                vector.integerArray.hexString == integerArray,
                "integer-array fixture drift for \(vector.name)")
            #expect(
                vector.byteString.hexString == byteString,
                "byte-string fixture drift for \(vector.name)")
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        let expected = vectors.flatMap {
            ["\($0.name).json", "\($0.name).integer-array.cbor.hex",
             "\($0.name).byte-string.cbor.hex"]
        } + ["README.md"]
        #expect(files == expected.sorted())
    }

    @Test func bothSpellingsDecodeToTheSameValue() throws {
        for vector in try Self.vectors() {
            #expect(try vector.decodesBack(vector.integerArray), "\(vector.name), integer array")
            #expect(try vector.decodesBack(vector.byteString), "\(vector.name), byte string")
        }
    }

    /// Every `Data` and nothing else changes spelling, and the byte string is never longer.
    @Test func theSpellingsDifferOnlyInTheirBytes() throws {
        for vector in try Self.vectors() {
            let arrayTree = try CBORValue.parse(Array(vector.integerArray))
            let byteTree = try CBORValue.parse(Array(vector.byteString))
            #expect(Self.byteStringCount(in: arrayTree) == vector.wrapperCount, "\(vector.name)")
            #expect(
                Self.byteStringCount(in: byteTree) == vector.dataCount + vector.wrapperCount,
                "\(vector.name)")
            #expect(
                Self.spelledAsIntegers(byteTree) == Self.spelledAsIntegers(arrayTree),
                "\(vector.name)")
            #expect(vector.byteString.count <= vector.integerArray.count, "\(vector.name)")
        }
    }

    private static func hex(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
