import Foundation

@testable import HydrangeaProtocol

// THE REFERENCE CODEC: the encoder, the decoder and the CBOR tree of `HydrangeaProtocol` exactly as
// they were before OPT-1.1 item 1 and 2 (the single-buffer encoder, the slice decoder), copied from
// `refs/nucleic-recovery/opt-1.1-codec-base` and renamed (`Ref` prefix) so that it can live beside the
// new implementation. TEST ONLY, never shipped. `CBORCodecDifferentialTests` proves the new codec
// writes the same bytes, reads the same values, and refuses the same inputs with the same errors.
// Do not edit it to follow the product: it is the definition of "unchanged".
//
// The only edits to the copy: the type names, `public` dropped, and the byte-string wrapper
// `CBORByteString` (which stays in the product) left out.


/// A decoded CBOR data item (RFC 8949), used as the intermediate tree between bytes and
/// `Codable`. We only need the subset the sync wire layer exercises: the encoder emits
/// definite-length items and float64s; the parser accepts that subset and rejects the rest.
///
/// Why CBOR (SYNC_PROTOCOL §5): the event-heavy transcript path is more compact than JSON,
/// and the same `Codable` types serialize over both LAN and the future relay unchanged.
enum RefCBORValue: Equatable {
    case unsigned(UInt64)        // major 0
    case negative(UInt64)        // major 1 — represents -1 - n
    case bytes([UInt8])          // major 2
    case text(String)            // major 3
    case array([RefCBORValue])      // major 4
    case map([(RefCBORValue, RefCBORValue)])  // major 5 (text keys in practice)
    case bool(Bool)              // major 7 / 20,21
    case null                    // major 7 / 22
    case undefined               // major 7 / 23
    case float(Double)           // major 7 / 27 (float64)

    static func == (lhs: RefCBORValue, rhs: RefCBORValue) -> Bool {
        switch (lhs, rhs) {
        case (.unsigned(let a), .unsigned(let b)): return a == b
        case (.negative(let a), .negative(let b)): return a == b
        case (.bytes(let a), .bytes(let b)): return a == b
        case (.text(let a), .text(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.map(let a), .map(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.bool(let a), .bool(let b)): return a == b
        case (.null, .null), (.undefined, .undefined): return true
        case (.float(let a), .float(let b)): return a.bitPattern == b.bitPattern
        default: return false
        }
    }
}

// MARK: - Serialization (deterministic: definite lengths, sorted map keys, float64)

extension RefCBORValue {
    func serialized() -> [UInt8] {
        var out: [UInt8] = []
        write(into: &out)
        return out
    }

    private func write(into out: inout [UInt8]) {
        switch self {
        case .unsigned(let n):
            RefCBORValue.writeHead(major: 0, value: n, into: &out)
        case .negative(let n):
            RefCBORValue.writeHead(major: 1, value: n, into: &out)
        case .bytes(let b):
            RefCBORValue.writeHead(major: 2, value: UInt64(b.count), into: &out)
            out.append(contentsOf: b)
        case .text(let s):
            let u = Array(s.utf8)
            RefCBORValue.writeHead(major: 3, value: UInt64(u.count), into: &out)
            out.append(contentsOf: u)
        case .array(let items):
            RefCBORValue.writeHead(major: 4, value: UInt64(items.count), into: &out)
            for item in items { item.write(into: &out) }
        case .map(let pairs):
            // Deterministic ordering: sort by the encoded key bytes. Keeps
            // `[String: JSONValue]` (nondeterministic dict iteration) stable on the wire.
            let encoded = pairs.map { (key, value) -> (k: [UInt8], v: RefCBORValue) in
                (key.serialized(), value)
            }.sorted { refLexLess($0.k, $1.k) }
            RefCBORValue.writeHead(major: 5, value: UInt64(encoded.count), into: &out)
            for pair in encoded {
                out.append(contentsOf: pair.k)
                pair.v.write(into: &out)
            }
        case .bool(let b):
            out.append(b ? 0xf5 : 0xf4)
        case .null:
            out.append(0xf6)
        case .undefined:
            out.append(0xf7)
        case .float(let d):
            out.append(0xfb)
            var be = d.bitPattern.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
    }

    private static func writeHead(major: UInt8, value: UInt64, into out: inout [UInt8]) {
        let high = major << 5
        switch value {
        case 0..<24:
            out.append(high | UInt8(value))
        case 24..<0x100:
            out.append(high | 24)
            out.append(UInt8(value))
        case 0x100..<0x1_0000:
            out.append(high | 25)
            out.append(UInt8(value >> 8))
            out.append(UInt8(value & 0xff))
        case 0x1_0000..<0x1_0000_0000:
            out.append(high | 26)
            for shift in stride(from: 24, through: 0, by: -8) {
                out.append(UInt8((value >> UInt64(shift)) & 0xff))
            }
        default:
            out.append(high | 27)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((value >> UInt64(shift)) & 0xff))
            }
        }
    }

    private func refLexLess(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        for (x, y) in zip(a, b) where x != y { return x < y }
        return a.count < b.count
    }
}

// MARK: - Parsing

enum RefCBORParseError: Error, Equatable {
    case truncated
    case unsupportedAdditionalInfo(major: UInt8, info: UInt8)
    case indefiniteLengthUnsupported
    case invalidUTF8
    case trailingBytes
    /// Arrays and maps nested deeper than `RefCBORValue.maximumNestingDepth`.
    case nestingTooDeep
}

extension RefCBORValue {
    /// The deepest nesting of arrays and maps the parser accepts; the top-level item is depth 1.
    /// The package's typed messages reach depth 7 (the deepest item in `hydrangea/fixtures/`, a
    /// hydrangead `sessionEvents` reply); free-form `JSONValue` content (tool inputs, agent
    /// payloads) adds its own nesting below that, rarely more than a few dozen levels.
    ///
    /// The bound is set by the `Codable` pass, the deepest recursion of the three (parse, decode,
    /// release): measured on a debug build (aarch64, Swift 6.3), decoding nested `JSONValue`
    /// objects costs about 4 KiB of stack per level (arrays about 2.9 KiB; an optimised build about
    /// 2.6 KiB), so a 512 KiB thread (a Darwin secondary or cooperative-pool thread) overflowed at
    /// 129 levels. 64 levels use about 260 KB in the worst case, half that stack, leaving the other
    /// half for the caller. `RefCBOREncoder` refuses to produce deeper nesting, so a sender learns of
    /// it instead of the receiver dropping the message.
    static let maximumNestingDepth = 64

    /// The most elements an array or map reserves room for up front. Only a capacity hint: a
    /// longer collection still decodes in full, growing as it goes. Without the cap, every level
    /// of a nested chain would reserve room for a count bounded only by the remaining input.
    static let maximumReservedCapacity = 1024

    /// Parse exactly one top-level item; throws if trailing bytes remain. Total on hostile bytes:
    /// any length or count longer than the input that remains is `truncated` (so none is ever
    /// converted to `Int` out of range or reserved for), and nesting past `maximumNestingDepth`
    /// is `nestingTooDeep`.
    static func parse(_ bytes: [UInt8]) throws -> RefCBORValue {
        var cursor = 0
        let value = try parseItem(bytes, &cursor, depth: 1)
        guard cursor == bytes.count else { throw RefCBORParseError.trailingBytes }
        return value
    }

    private static func parseItem(
        _ bytes: [UInt8], _ cursor: inout Int, depth: Int
    ) throws -> RefCBORValue {
        guard cursor < bytes.count else { throw RefCBORParseError.truncated }
        let initial = bytes[cursor]; cursor += 1
        let major = initial >> 5
        let info = initial & 0x1f

        switch major {
        case 0:
            return .unsigned(try readLength(bytes, &cursor, info: info, major: major))
        case 1:
            return .negative(try readLength(bytes, &cursor, info: info, major: major))
        case 2:
            let count = try readCount(bytes, &cursor, info: info, major: major, minimumItemBytes: 1)
            return .bytes(try take(bytes, &cursor, count))
        case 3:
            let count = try readCount(bytes, &cursor, info: info, major: major, minimumItemBytes: 1)
            let raw = try take(bytes, &cursor, count)
            guard let s = String(bytes: raw, encoding: .utf8) else { throw RefCBORParseError.invalidUTF8 }
            return .text(s)
        case 4:
            guard depth <= maximumNestingDepth else { throw RefCBORParseError.nestingTooDeep }
            // Every element takes at least one byte.
            let count = try readCount(bytes, &cursor, info: info, major: major, minimumItemBytes: 1)
            var items: [RefCBORValue] = []
            items.reserveCapacity(min(count, maximumReservedCapacity))
            for _ in 0..<count { items.append(try parseItem(bytes, &cursor, depth: depth + 1)) }
            return .array(items)
        case 5:
            guard depth <= maximumNestingDepth else { throw RefCBORParseError.nestingTooDeep }
            // Every pair takes at least two bytes.
            let count = try readCount(bytes, &cursor, info: info, major: major, minimumItemBytes: 2)
            var pairs: [(RefCBORValue, RefCBORValue)] = []
            pairs.reserveCapacity(min(count, maximumReservedCapacity))
            for _ in 0..<count {
                let k = try parseItem(bytes, &cursor, depth: depth + 1)
                let v = try parseItem(bytes, &cursor, depth: depth + 1)
                pairs.append((k, v))
            }
            return .map(pairs)
        case 7:
            switch info {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            case 23: return .undefined
            case 25:  // float16
                let raw = try take(bytes, &cursor, 2)
                return .float(decodeFloat16(raw))
            case 26:  // float32
                let raw = try take(bytes, &cursor, 4)
                let bits = raw.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                return .float(Double(Float(bitPattern: bits)))
            case 27:  // float64
                let raw = try take(bytes, &cursor, 8)
                let bits = raw.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                return .float(Double(bitPattern: bits))
            default:
                throw RefCBORParseError.unsupportedAdditionalInfo(major: major, info: info)
            }
        default:
            throw RefCBORParseError.unsupportedAdditionalInfo(major: major, info: info)
        }
    }

    private static func readLength(
        _ bytes: [UInt8], _ cursor: inout Int, info: UInt8, major: UInt8
    ) throws -> UInt64 {
        switch info {
        case 0..<24:
            return UInt64(info)
        case 24:
            return UInt64(try take(bytes, &cursor, 1)[0])
        case 25:
            return try take(bytes, &cursor, 2).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        case 26:
            return try take(bytes, &cursor, 4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        case 27:
            return try take(bytes, &cursor, 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        case 31:
            throw RefCBORParseError.indefiniteLengthUnsupported
        default:
            throw RefCBORParseError.unsupportedAdditionalInfo(major: major, info: info)
        }
    }

    /// A string length or an array/map count, refused as `truncated` when the bytes that remain
    /// could not hold that many items of at least `minimumItemBytes` each. A count that passes
    /// therefore fits in `Int` and is no larger than the input justifies.
    private static func readCount(
        _ bytes: [UInt8], _ cursor: inout Int, info: UInt8, major: UInt8, minimumItemBytes: Int
    ) throws -> Int {
        let length = try readLength(bytes, &cursor, info: info, major: major)
        let remaining = bytes.count - cursor
        guard remaining >= 0,
              length <= UInt64(remaining / minimumItemBytes),
              let count = Int(exactly: length)
        else { throw RefCBORParseError.truncated }
        return count
    }

    private static func take(_ bytes: [UInt8], _ cursor: inout Int, _ count: Int) throws -> [UInt8] {
        // `count <= remaining`, not `cursor + count <= bytes.count`, which overflows on a huge count.
        guard count >= 0, cursor >= 0, cursor <= bytes.count, count <= bytes.count - cursor else {
            throw RefCBORParseError.truncated
        }
        defer { cursor += count }
        return Array(bytes[cursor..<cursor + count])
    }

    private static func decodeFloat16(_ raw: [UInt8]) -> Double {
        let bits = UInt16(raw[0]) << 8 | UInt16(raw[1])
        let sign = (bits >> 15) & 0x1
        let exp = (bits >> 10) & 0x1f
        let frac = bits & 0x3ff
        let value: Double
        if exp == 0 {
            value = Double(frac) * pow(2.0, -24)
        } else if exp == 0x1f {
            value = frac == 0 ? .infinity : .nan
        } else {
            value = (1.0 + Double(frac) / 1024.0) * pow(2.0, Double(Int(exp) - 15))
        }
        return sign == 1 ? -value : value
    }
}



/// Encodes any `Encodable` to deterministic CBOR bytes (SYNC_PROTOCOL §5). Mirrors the
/// `JSONEncoder` surface so call sites swap encoders without ceremony. Dates ride through
/// as their `Codable` default (a `Double` seconds-since-reference) — both peers use this
/// codec, so no date-strategy negotiation is needed. `Data` rides as its `Codable` default too
/// (an array of integers) unless `Options.dataAsByteString` is set, which is negotiated per peer.
/// Under that option a `Data` passed through a generic `encode` becomes a byte string; one forwarded
/// with `data.encode(to:)` or `superEncoder` stays an integer array.
struct RefCBOREncoder: Sendable {
    /// Choices that change the bytes. The empty set, the default, writes exactly the form the
    /// protocol-abi corpus pins.
    struct Options: OptionSet, Sendable {
        let rawValue: Int
        init(rawValue: Int) { self.rawValue = rawValue }

        /// Values typed `Data` that pass through a container's generic `encode` become CBOR byte
        /// strings (major 2) instead of `Data`'s `Codable` form, an array of integers that costs up
        /// to two bytes per byte (1.9× for sealed bytes). A `Data` forwarded with
        /// `data.encode(to:)` or `superEncoder`, and any `[UInt8]`, stays an integer array.
        /// This `RefCBORDecoder` reads either form, but an older one cannot decode a frame that
        /// carries a byte string where it expects `Data`, so set this only toward a peer that
        /// advertised `WireClientCapabilities.canReceiveByteStrings`.
        static let dataAsByteString = Options(rawValue: 1 << 0)
    }

    let wireDialect: HydrangeaWireDialect
    let options: Options

    /// Defaults to v1 so ordinary encoding and the frozen v1 ABI corpus remain byte-identical.
    /// Network sessions pass their negotiated dialect explicitly.
    init(wireDialect: HydrangeaWireDialect = .v1, options: Options = []) {
        self.wireDialect = wireDialect
        self.options = options
    }

    /// Throws `EncodingError.invalidValue` for a value whose arrays and maps nest deeper than
    /// `RefCBORDecoder` accepts (`RefCBORValue.maximumNestingDepth`, the top-level item being depth 1):
    /// the receiver would refuse the frame, and a secure channel skips a frame it cannot decode,
    /// so the message would vanish without either side knowing. The sender gets the error instead.
    func encode<T: Encodable>(_ value: T) throws -> Data {
        // Through `refEncodeChild` so a top-level leaf takes the same path as a nested one.
        let root = try refEncodeChild(
            value, codingPath: [],
            context: RefEncodeContext(wireDialect: wireDialect, options: options), depth: 1)
        let resolved: RefCBORValue
        do {
            resolved = try root.resolve(depth: 1)
        } catch is RefCBORNestingTooDeep {
            throw RefCBORNestingTooDeep.error(value, codingPath: [])
        }
        return Data(resolved.serialized())
    }
}

// MARK: - Building tree (reference-typed so nested containers mutate in place)

private final class RefRefArray { var items: [RefNode] = [] }
private final class RefRefMap { var order: [String] = []; var items: [String: RefNode] = [:] }

private enum RefNode {
    case value(RefCBORValue)
    case array(RefRefArray)
    case map(RefRefMap)

    /// The built value, refusing an array or map deeper than the decoder accepts. `depth` is this
    /// node's own nesting depth, counted the parser's way: the top-level item is 1, and only arrays
    /// and maps are limited (a leaf one level below the deepest allowed collection is fine).
    func resolve(depth: Int) throws -> RefCBORValue {
        switch self {
        case .value(let v):
            return v
        case .array(let a):
            guard depth <= RefCBORValue.maximumNestingDepth else { throw RefCBORNestingTooDeep() }
            return .array(try a.items.map { try $0.resolve(depth: depth + 1) })
        case .map(let m):
            guard depth <= RefCBORValue.maximumNestingDepth else { throw RefCBORNestingTooDeep() }
            return .map(try m.order.map { (.text($0), try m.items[$0]!.resolve(depth: depth + 1)) })
        }
    }
}

/// Nesting past `RefCBORValue.maximumNestingDepth`, the decoder's limit, reported to the caller of
/// `RefCBOREncoder.encode` as an `EncodingError`.
private struct RefCBORNestingTooDeep: Error {
    static func error(_ value: Any, codingPath: [CodingKey]) -> EncodingError {
        EncodingError.invalidValue(value, .init(
            codingPath: codingPath,
            debugDescription: "arrays and maps nest deeper than \(RefCBORValue.maximumNestingDepth) levels, "
                + "which RefCBORDecoder refuses"))
    }
}

/// What every encoder and container of one `encode` call shares.
private struct RefEncodeContext {
    let wireDialect: HydrangeaWireDialect
    let options: RefCBOREncoder.Options
}

private final class _RefCBOREncoder: Encoder {
    var codingPath: [CodingKey]
    let context: RefEncodeContext
    /// The nesting depth of the item this encoder builds (the top-level item is 1).
    let depth: Int
    var userInfo: [CodingUserInfoKey: Any] { [.hydrangeaWireDialect: context.wireDialect] }
    var root: RefNode?

    init(codingPath: [CodingKey], context: RefEncodeContext, depth: Int) {
        self.codingPath = codingPath
        self.context = context
        self.depth = depth
    }

    func finalValue() throws -> RefCBORValue { try (root ?? .value(.null)).resolve(depth: depth) }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let map: RefRefMap
        if case .map(let existing) = root { map = existing }
        else { map = RefRefMap(); root = .map(map) }
        return KeyedEncodingContainer(RefCBORKeyedContainer<Key>(
            codingPath: codingPath, map: map, context: context, depth: depth))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        let arr: RefRefArray
        if case .array(let existing) = root { arr = existing }
        else { arr = RefRefArray(); root = .array(arr) }
        return RefCBORUnkeyedContainer(
            codingPath: codingPath, array: arr, context: context, depth: depth)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        RefCBORSingleValueContainer(
            codingPath: codingPath,
            sink: { [weak self] node in self?.root = node },
            context: context, depth: depth)
    }
}

// Encode a nested Encodable into a fresh sub-encoder and return its built node. `depth` is the
// nesting depth of the item it becomes. A child at `maximumNestingDepth + 2` exists only below a
// collection that is already too deep, so it is refused here, which bounds the recursion on a
// value nested without limit; the exact rule is applied in `RefNode.resolve(depth:)`, which also
// sees containers made with `nestedContainer` and `nestedUnkeyedContainer`.
private func refEncodeChild(
    _ value: Encodable, codingPath: [CodingKey], context: RefEncodeContext, depth: Int
) throws -> RefNode {
    if let json = refBoxPrimitive(value, options: context.options) { return .value(json) }
    guard depth <= RefCBORValue.maximumNestingDepth + 1 else {
        throw RefCBORNestingTooDeep.error(value, codingPath: codingPath)
    }
    let sub = _RefCBOREncoder(codingPath: codingPath, context: context, depth: depth)
    try value.encode(to: sub)
    return sub.root ?? .value(.null)
}

// Fast-path primitives so we don't spin up a sub-encoder for leaves.
private func refBoxPrimitive(_ value: Encodable, options: RefCBOREncoder.Options) -> RefCBORValue? {
    switch value {
    case let v as String: return .text(v)
    case let v as Bool: return .bool(v)
    case let v as Double: return .float(v)
    case let v as Float: return .float(Double(v))
    case let v as Int: return refIntNode(Int64(v))
    case let v as Int8: return refIntNode(Int64(v))
    case let v as Int16: return refIntNode(Int64(v))
    case let v as Int32: return refIntNode(Int64(v))
    case let v as Int64: return refIntNode(v)
    case let v as UInt: return .unsigned(UInt64(v))
    case let v as UInt8: return .unsigned(UInt64(v))
    case let v as UInt16: return .unsigned(UInt64(v))
    case let v as UInt32: return .unsigned(UInt64(v))
    case let v as UInt64: return .unsigned(v)
    case let v as CBORByteString: return .bytes(Array(v.data))
    // Otherwise `Data` encodes itself below: an unkeyed container of `UInt8`, one node per byte.
    case let v as Data where options.contains(.dataAsByteString): return .bytes(Array(v))
    default: return nil
    }
}

private func refIntNode(_ v: Int64) -> RefCBORValue {
    v >= 0 ? .unsigned(UInt64(v)) : .negative(UInt64(-1 - v))
}

// MARK: - Keyed

private struct RefCBORKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var codingPath: [CodingKey]
    let map: RefRefMap
    let context: RefEncodeContext
    /// The map's own depth; its values are one deeper.
    let depth: Int

    private func store(_ node: RefNode, _ key: Key) {
        if map.items[key.stringValue] == nil { map.order.append(key.stringValue) }
        map.items[key.stringValue] = node
    }

    mutating func encodeNil(forKey key: Key) throws { store(.value(.null), key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { store(.value(.bool(value)), key) }
    mutating func encode(_ value: String, forKey key: Key) throws { store(.value(.text(value)), key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { store(.value(.float(value)), key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { store(.value(.float(Double(value))), key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { store(.value(refIntNode(Int64(value))), key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { store(.value(refIntNode(Int64(value))), key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { store(.value(refIntNode(Int64(value))), key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { store(.value(refIntNode(Int64(value))), key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { store(.value(refIntNode(value)), key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { store(.value(.unsigned(value)), key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        store(try refEncodeChild(
            value, codingPath: codingPath + [key], context: context, depth: depth + 1), key)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = RefRefMap()
        store(.map(child), key)
        return KeyedEncodingContainer(
            RefCBORKeyedContainer<NestedKey>(
                codingPath: codingPath + [key], map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let child = RefRefArray()
        store(.array(child), key)
        return RefCBORUnkeyedContainer(
            codingPath: codingPath + [key], array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _RefCBOREncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        _RefCBOREncoder(codingPath: codingPath + [key], context: context, depth: depth + 1)
    }
}

// MARK: - Unkeyed

private struct RefCBORUnkeyedContainer: UnkeyedEncodingContainer {
    var codingPath: [CodingKey]
    let array: RefRefArray
    let context: RefEncodeContext
    /// The array's own depth; its elements are one deeper.
    let depth: Int
    var count: Int { array.items.count }

    mutating func encodeNil() throws { array.items.append(.value(.null)) }
    mutating func encode(_ value: Bool) throws { array.items.append(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { array.items.append(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { array.items.append(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { array.items.append(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { array.items.append(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { array.items.append(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { array.items.append(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { array.items.append(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { array.items.append(.value(refIntNode(value))) }
    mutating func encode(_ value: UInt) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { array.items.append(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        array.items.append(try refEncodeChild(
            value, codingPath: codingPath, context: context, depth: depth + 1))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = RefRefMap()
        array.items.append(.map(child))
        return KeyedEncodingContainer(
            RefCBORKeyedContainer<NestedKey>(
                codingPath: codingPath, map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let child = RefRefArray()
        array.items.append(.array(child))
        return RefCBORUnkeyedContainer(
            codingPath: codingPath, array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _RefCBOREncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
}

// MARK: - Single value

private struct RefCBORSingleValueContainer: SingleValueEncodingContainer {
    var codingPath: [CodingKey]
    let sink: (RefNode) -> Void
    let context: RefEncodeContext
    /// The depth of the item this container replaces: a single value is that item, not a child.
    let depth: Int

    mutating func encodeNil() throws { sink(.value(.null)) }
    mutating func encode(_ value: Bool) throws { sink(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { sink(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { sink(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { sink(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { sink(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { sink(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { sink(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { sink(.value(refIntNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { sink(.value(refIntNode(value))) }
    mutating func encode(_ value: UInt) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { sink(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        sink(try refEncodeChild(value, codingPath: codingPath, context: context, depth: depth))
    }
}


/// Decodes deterministic CBOR bytes (from `RefCBOREncoder`) back into `Decodable` values.
/// Numeric decoding is type-flexible: a CBOR integer satisfies a requested `Double`
/// (so `JSONValue`'s number probing works) and vice-versa where lossless. Bytes are flexible the
/// same way: a byte string (`RefCBOREncoder.Options.dataAsByteString`, `CBORByteString`) decodes
/// wherever its integer-array form would, so `Data` reads either form at any depth.
struct RefCBORDecoder: Sendable {
    init() {}

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let root = try RefCBORValue.parse(Array(data))
        let decoder = _RefCBORDecoder(value: root, codingPath: [])
        return try decoder.decode(T.self)
    }
}

private struct _RefCBORDecoder: Decoder {
    let value: RefCBORValue
    var codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any] = [:]

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .map(let pairs) = value else {
            throw typeMismatch([String: Any].self, "keyed container")
        }
        var dict: [String: RefCBORValue] = [:]
        for (k, v) in pairs { if case .text(let key) = k { dict[key] = v } }
        return KeyedDecodingContainer(RefCBORKeyedDecoding(codingPath: codingPath, dict: dict))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        switch value {
        case .array(let items):
            return RefCBORUnkeyedDecoding(codingPath: codingPath, items: items)
        case .bytes(let bytes):
            // A byte string read as its integer array, for whoever gets here without `decode`
            // below (`Data(from:)` called directly, or `JSONValue` probing for an array).
            return RefCBORUnkeyedDecoding(
                codingPath: codingPath, items: bytes.map { .unsigned(UInt64($0)) })
        default:
            throw typeMismatch([Any].self, "unkeyed container")
        }
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        RefCBORSingleValueDecoding(codingPath: codingPath, value: value)
    }

    /// `T` from this item; every container's generic `decode` comes through here. A byte string
    /// becomes `Data` in one copy, where `Data(from:)` would take it one `UInt8` node at a time.
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if type == Data.self, case .bytes(let bytes) = value, let data = Data(bytes) as? T {
            return data
        }
        return try T(from: self)
    }

    private func typeMismatch(_ type: Any.Type, _ desc: String) -> DecodingError {
        DecodingError.typeMismatch(
            type, .init(codingPath: codingPath, debugDescription: "Expected \(desc), got \(value.shape)"))
    }
}

// MARK: - Numeric coercion helpers

private enum RefCBORNumber {
    static func double(_ v: RefCBORValue, _ path: [CodingKey]) throws -> Double {
        switch v {
        case .float(let d): return d
        case .unsigned(let n): return Double(n)
        case .negative(let n): return -1 - Double(n)
        default: throw mismatch(Double.self, v, path)
        }
    }

    static func int64(_ v: RefCBORValue, _ path: [CodingKey]) throws -> Int64 {
        switch v {
        case .unsigned(let n):
            guard n <= UInt64(Int64.max) else { throw overflow(Int64.self, path) }
            return Int64(n)
        case .negative(let n):
            guard n <= UInt64(Int64.max) else { throw overflow(Int64.self, path) }
            return -1 - Int64(n)
        case .float(let d) where d == d.rounded():
            // A whole float in range converts exactly as before; one out of range (1e300, ±inf,
            // 2^63) is an overflow error where `Int64(d)` trapped.
            guard let n = Int64(exactly: d) else { throw overflow(Int64.self, path) }
            return n
        default:
            throw mismatch(Int64.self, v, path)
        }
    }

    static func uint64(_ v: RefCBORValue, _ path: [CodingKey]) throws -> UInt64 {
        switch v {
        case .unsigned(let n): return n
        case .float(let d) where d >= 0 && d == d.rounded():
            // `-0.0` passes `d >= 0`; its magnitude converts to 0, as `UInt64(d)` did.
            guard let n = UInt64(exactly: d.magnitude) else { throw overflow(UInt64.self, path) }
            return n
        default: throw mismatch(UInt64.self, v, path)
        }
    }

    /// `int64` narrowed to `T`, an overflow error (never a trap) when it does not fit.
    static func signed<T: FixedWidthInteger & SignedInteger>(
        _ type: T.Type, _ v: RefCBORValue, _ path: [CodingKey]
    ) throws -> T {
        guard let n = T(exactly: try int64(v, path)) else { throw overflow(T.self, path) }
        return n
    }

    /// `uint64` narrowed to `T`, an overflow error (never a trap) when it does not fit: a byte
    /// above 255 in a `Data` integer array, for one.
    static func unsigned<T: FixedWidthInteger & UnsignedInteger>(
        _ type: T.Type, _ v: RefCBORValue, _ path: [CodingKey]
    ) throws -> T {
        guard let n = T(exactly: try uint64(v, path)) else { throw overflow(T.self, path) }
        return n
    }

    static func mismatch(_ t: Any.Type, _ v: RefCBORValue, _ path: [CodingKey]) -> DecodingError {
        DecodingError.typeMismatch(
            t, .init(codingPath: path, debugDescription: "Cannot decode \(t) from \(v.shape)"))
    }
    static func overflow(_ t: Any.Type, _ path: [CodingKey]) -> DecodingError {
        DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "\(t) overflow"))
    }
}

private extension RefCBORValue {
    /// What a decoding error says about the item it could not use: the major type and, for a
    /// string or a collection, its length, never its contents. Interpolating the item itself would
    /// print its whole subtree by reflection, and `JSONValue` probes three or four types per level
    /// with `try?`, so every level of a nested value would print everything below it: work
    /// proportional to size times depth, and a recursion as deep as the value, from any peer.
    var shape: String {
        switch self {
        case .unsigned: return "unsigned integer"
        case .negative: return "negative integer"
        case .bytes(let b): return "byte string(\(b.count))"
        case .text(let s): return "text string(\(s.utf8.count))"
        case .array(let items): return "array(\(items.count))"
        case .map(let pairs): return "map(\(pairs.count))"
        case .bool: return "bool"
        case .null: return "null"
        case .undefined: return "undefined"
        case .float: return "float"
        }
    }
}

// MARK: - Single value

private struct RefCBORSingleValueDecoding: SingleValueDecodingContainer {
    var codingPath: [CodingKey]
    let value: RefCBORValue

    func decodeNil() -> Bool {
        if case .null = value { return true }
        if case .undefined = value { return true }
        return false
    }
    func decode(_ type: Bool.Type) throws -> Bool {
        guard case .bool(let b) = value else { throw RefCBORNumber.mismatch(Bool.self, value, codingPath) }
        return b
    }
    func decode(_ type: String.Type) throws -> String {
        guard case .text(let s) = value else { throw RefCBORNumber.mismatch(String.self, value, codingPath) }
        return s
    }
    func decode(_ type: Double.Type) throws -> Double { try RefCBORNumber.double(value, codingPath) }
    func decode(_ type: Float.Type) throws -> Float { Float(try RefCBORNumber.double(value, codingPath)) }
    func decode(_ type: Int.Type) throws -> Int { try RefCBORNumber.signed(Int.self, value, codingPath) }
    func decode(_ type: Int8.Type) throws -> Int8 { try RefCBORNumber.signed(Int8.self, value, codingPath) }
    func decode(_ type: Int16.Type) throws -> Int16 { try RefCBORNumber.signed(Int16.self, value, codingPath) }
    func decode(_ type: Int32.Type) throws -> Int32 { try RefCBORNumber.signed(Int32.self, value, codingPath) }
    func decode(_ type: Int64.Type) throws -> Int64 { try RefCBORNumber.int64(value, codingPath) }
    func decode(_ type: UInt.Type) throws -> UInt { try RefCBORNumber.unsigned(UInt.self, value, codingPath) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try RefCBORNumber.unsigned(UInt8.self, value, codingPath) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try RefCBORNumber.unsigned(UInt16.self, value, codingPath) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try RefCBORNumber.unsigned(UInt32.self, value, codingPath) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try RefCBORNumber.uint64(value, codingPath) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try _RefCBORDecoder(value: value, codingPath: codingPath).decode(T.self)
    }
}

// MARK: - Keyed

private struct RefCBORKeyedDecoding<Key: CodingKey>: KeyedDecodingContainerProtocol {
    var codingPath: [CodingKey]
    let dict: [String: RefCBORValue]
    var allKeys: [Key] { dict.keys.compactMap { Key(stringValue: $0) } }

    func contains(_ key: Key) -> Bool { dict[key.stringValue] != nil }

    private func sub(_ key: Key) throws -> _RefCBORDecoder {
        guard let v = dict[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key, .init(codingPath: codingPath, debugDescription: "No value for \(key.stringValue)"))
        }
        return _RefCBORDecoder(value: v, codingPath: codingPath + [key])
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let v = dict[key.stringValue] else { return true }
        if case .null = v { return true }
        if case .undefined = v { return true }
        return false
    }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try sub(key).singleValueContainer().decode(Bool.self) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try sub(key).singleValueContainer().decode(String.self) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try sub(key).singleValueContainer().decode(Double.self) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try sub(key).singleValueContainer().decode(Float.self) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try sub(key).singleValueContainer().decode(Int.self) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try sub(key).singleValueContainer().decode(Int8.self) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try sub(key).singleValueContainer().decode(Int16.self) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try sub(key).singleValueContainer().decode(Int32.self) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try sub(key).singleValueContainer().decode(Int64.self) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try sub(key).singleValueContainer().decode(UInt.self) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try sub(key).singleValueContainer().decode(UInt8.self) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try sub(key).singleValueContainer().decode(UInt16.self) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try sub(key).singleValueContainer().decode(UInt32.self) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try sub(key).singleValueContainer().decode(UInt64.self) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try sub(key).decode(T.self) }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type, forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        try sub(key).container(keyedBy: NestedKey.self)
    }
    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try sub(key).unkeyedContainer()
    }
    func superDecoder() throws -> Decoder { _RefCBORDecoder(value: .map([]), codingPath: codingPath) }
    func superDecoder(forKey key: Key) throws -> Decoder { try sub(key) }
}

// MARK: - Unkeyed

private struct RefCBORUnkeyedDecoding: UnkeyedDecodingContainer {
    var codingPath: [CodingKey]
    let items: [RefCBORValue]
    var count: Int? { items.count }
    var isAtEnd: Bool { currentIndex >= items.count }
    var currentIndex: Int = 0

    private mutating func next() throws -> _RefCBORDecoder {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                Any.self, .init(codingPath: codingPath, debugDescription: "Unkeyed container at end"))
        }
        defer { currentIndex += 1 }
        return _RefCBORDecoder(value: items[currentIndex], codingPath: codingPath)
    }

    mutating func decodeNil() throws -> Bool {
        if isAtEnd { return false }
        if case .null = items[currentIndex] { currentIndex += 1; return true }
        return false
    }
    mutating func decode(_ type: Bool.Type) throws -> Bool { try next().singleValueContainer().decode(Bool.self) }
    mutating func decode(_ type: String.Type) throws -> String { try next().singleValueContainer().decode(String.self) }
    mutating func decode(_ type: Double.Type) throws -> Double { try next().singleValueContainer().decode(Double.self) }
    mutating func decode(_ type: Float.Type) throws -> Float { try next().singleValueContainer().decode(Float.self) }
    mutating func decode(_ type: Int.Type) throws -> Int { try next().singleValueContainer().decode(Int.self) }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try next().singleValueContainer().decode(Int8.self) }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try next().singleValueContainer().decode(Int16.self) }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try next().singleValueContainer().decode(Int32.self) }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try next().singleValueContainer().decode(Int64.self) }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try next().singleValueContainer().decode(UInt.self) }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try next().singleValueContainer().decode(UInt8.self) }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try next().singleValueContainer().decode(UInt16.self) }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try next().singleValueContainer().decode(UInt32.self) }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next().singleValueContainer().decode(UInt64.self) }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next().decode(T.self) }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        try next().container(keyedBy: NestedKey.self)
    }
    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try next().unkeyedContainer()
    }
    mutating func superDecoder() throws -> Decoder { try next() }
}
