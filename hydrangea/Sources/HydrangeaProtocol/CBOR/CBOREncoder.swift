import Foundation

/// Encodes any `Encodable` to deterministic CBOR bytes (SYNC_PROTOCOL §5). Mirrors the
/// `JSONEncoder` surface so call sites swap encoders without ceremony. Dates ride through
/// as their `Codable` default (a `Double` seconds-since-reference) — both peers use this
/// codec, so no date-strategy negotiation is needed. `Data` rides as its `Codable` default too
/// (an array of integers) unless `Options.dataAsByteString` is set, which is negotiated per peer.
/// Under that option a `Data` passed through a generic `encode` becomes a byte string; one forwarded
/// with `data.encode(to:)` or `superEncoder` stays an integer array.
public struct CBOREncoder: Sendable {
    /// Choices that change the bytes. The empty set, the default, writes exactly the form the
    /// protocol-abi corpus pins.
    public struct Options: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Values typed `Data` that pass through a container's generic `encode` become CBOR byte
        /// strings (major 2) instead of `Data`'s `Codable` form, an array of integers that costs up
        /// to two bytes per byte (1.9× for sealed bytes). A `Data` forwarded with
        /// `data.encode(to:)` or `superEncoder`, and any `[UInt8]`, stays an integer array.
        /// This `CBORDecoder` reads either form, but an older one cannot decode a frame that
        /// carries a byte string where it expects `Data`, so set this only toward a peer that
        /// advertised `WireClientCapabilities.canReceiveByteStrings`.
        public static let dataAsByteString = Options(rawValue: 1 << 0)
    }

    public let wireDialect: HydrangeaWireDialect
    public let options: Options

    /// Defaults to v1 so ordinary encoding and the frozen v1 ABI corpus remain byte-identical.
    /// Network sessions pass their negotiated dialect explicitly.
    public init(wireDialect: HydrangeaWireDialect = .v1, options: Options = []) {
        self.wireDialect = wireDialect
        self.options = options
    }

    /// Throws `EncodingError.invalidValue` for a value whose arrays and maps nest deeper than
    /// `CBORDecoder` accepts (`CBORValue.maximumNestingDepth`, the top-level item being depth 1):
    /// the receiver would refuse the frame, and a secure channel skips a frame it cannot decode,
    /// so the message would vanish without either side knowing. The sender gets the error instead.
    public func encode<T: Encodable>(_ value: T) throws -> Data {
        // Through `encodeChild` so a top-level leaf takes the same path as a nested one.
        let root = try encodeChild(
            value, codingPath: [],
            context: EncodeContext(wireDialect: wireDialect, options: options), depth: 1)
        let resolved: CBORValue
        do {
            resolved = try root.resolve(depth: 1)
        } catch is CBORNestingTooDeep {
            throw CBORNestingTooDeep.error(value, codingPath: [])
        }
        return Data(resolved.serialized())
    }
}

// MARK: - Building tree (reference-typed so nested containers mutate in place)

private final class RefArray { var items: [Node] = [] }
private final class RefMap { var order: [String] = []; var items: [String: Node] = [:] }

private enum Node {
    case value(CBORValue)
    case array(RefArray)
    case map(RefMap)

    /// The built value, refusing an array or map deeper than the decoder accepts. `depth` is this
    /// node's own nesting depth, counted the parser's way: the top-level item is 1, and only arrays
    /// and maps are limited (a leaf one level below the deepest allowed collection is fine).
    func resolve(depth: Int) throws -> CBORValue {
        switch self {
        case .value(let v):
            return v
        case .array(let a):
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORNestingTooDeep() }
            return .array(try a.items.map { try $0.resolve(depth: depth + 1) })
        case .map(let m):
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORNestingTooDeep() }
            return .map(try m.order.map { (.text($0), try m.items[$0]!.resolve(depth: depth + 1)) })
        }
    }
}

/// Nesting past `CBORValue.maximumNestingDepth`, the decoder's limit, reported to the caller of
/// `CBOREncoder.encode` as an `EncodingError`.
private struct CBORNestingTooDeep: Error {
    static func error(_ value: Any, codingPath: [CodingKey]) -> EncodingError {
        EncodingError.invalidValue(value, .init(
            codingPath: codingPath,
            debugDescription: "arrays and maps nest deeper than \(CBORValue.maximumNestingDepth) levels, "
                + "which CBORDecoder refuses"))
    }
}

/// What every encoder and container of one `encode` call shares.
private struct EncodeContext {
    let wireDialect: HydrangeaWireDialect
    let options: CBOREncoder.Options
}

private final class _CBOREncoder: Encoder {
    var codingPath: [CodingKey]
    let context: EncodeContext
    /// The nesting depth of the item this encoder builds (the top-level item is 1).
    let depth: Int
    var userInfo: [CodingUserInfoKey: Any] { [.hydrangeaWireDialect: context.wireDialect] }
    var root: Node?

    init(codingPath: [CodingKey], context: EncodeContext, depth: Int) {
        self.codingPath = codingPath
        self.context = context
        self.depth = depth
    }

    func finalValue() throws -> CBORValue { try (root ?? .value(.null)).resolve(depth: depth) }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let map: RefMap
        if case .map(let existing) = root { map = existing }
        else { map = RefMap(); root = .map(map) }
        return KeyedEncodingContainer(CBORKeyedContainer<Key>(
            codingPath: codingPath, map: map, context: context, depth: depth))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        let arr: RefArray
        if case .array(let existing) = root { arr = existing }
        else { arr = RefArray(); root = .array(arr) }
        return CBORUnkeyedContainer(
            codingPath: codingPath, array: arr, context: context, depth: depth)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        CBORSingleValueContainer(
            codingPath: codingPath,
            sink: { [weak self] node in self?.root = node },
            context: context, depth: depth)
    }
}

// Encode a nested Encodable into a fresh sub-encoder and return its built node. `depth` is the
// nesting depth of the item it becomes. A child at `maximumNestingDepth + 2` exists only below a
// collection that is already too deep, so it is refused here, which bounds the recursion on a
// value nested without limit; the exact rule is applied in `Node.resolve(depth:)`, which also
// sees containers made with `nestedContainer` and `nestedUnkeyedContainer`.
private func encodeChild(
    _ value: Encodable, codingPath: [CodingKey], context: EncodeContext, depth: Int
) throws -> Node {
    if let json = boxPrimitive(value, options: context.options) { return .value(json) }
    guard depth <= CBORValue.maximumNestingDepth + 1 else {
        throw CBORNestingTooDeep.error(value, codingPath: codingPath)
    }
    let sub = _CBOREncoder(codingPath: codingPath, context: context, depth: depth)
    try value.encode(to: sub)
    return sub.root ?? .value(.null)
}

// Fast-path primitives so we don't spin up a sub-encoder for leaves.
private func boxPrimitive(_ value: Encodable, options: CBOREncoder.Options) -> CBORValue? {
    switch value {
    case let v as String: return .text(v)
    case let v as Bool: return .bool(v)
    case let v as Double: return .float(v)
    case let v as Float: return .float(Double(v))
    case let v as Int: return intNode(Int64(v))
    case let v as Int8: return intNode(Int64(v))
    case let v as Int16: return intNode(Int64(v))
    case let v as Int32: return intNode(Int64(v))
    case let v as Int64: return intNode(v)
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

private func intNode(_ v: Int64) -> CBORValue {
    v >= 0 ? .unsigned(UInt64(v)) : .negative(UInt64(-1 - v))
}

// MARK: - Keyed

private struct CBORKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var codingPath: [CodingKey]
    let map: RefMap
    let context: EncodeContext
    /// The map's own depth; its values are one deeper.
    let depth: Int

    private func store(_ node: Node, _ key: Key) {
        if map.items[key.stringValue] == nil { map.order.append(key.stringValue) }
        map.items[key.stringValue] = node
    }

    mutating func encodeNil(forKey key: Key) throws { store(.value(.null), key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { store(.value(.bool(value)), key) }
    mutating func encode(_ value: String, forKey key: Key) throws { store(.value(.text(value)), key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { store(.value(.float(value)), key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { store(.value(.float(Double(value))), key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { store(.value(intNode(value)), key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { store(.value(.unsigned(value)), key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        store(try encodeChild(
            value, codingPath: codingPath + [key], context: context, depth: depth + 1), key)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = RefMap()
        store(.map(child), key)
        return KeyedEncodingContainer(
            CBORKeyedContainer<NestedKey>(
                codingPath: codingPath + [key], map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let child = RefArray()
        store(.array(child), key)
        return CBORUnkeyedContainer(
            codingPath: codingPath + [key], array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _CBOREncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        _CBOREncoder(codingPath: codingPath + [key], context: context, depth: depth + 1)
    }
}

// MARK: - Unkeyed

private struct CBORUnkeyedContainer: UnkeyedEncodingContainer {
    var codingPath: [CodingKey]
    let array: RefArray
    let context: EncodeContext
    /// The array's own depth; its elements are one deeper.
    let depth: Int
    var count: Int { array.items.count }

    mutating func encodeNil() throws { array.items.append(.value(.null)) }
    mutating func encode(_ value: Bool) throws { array.items.append(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { array.items.append(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { array.items.append(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { array.items.append(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { array.items.append(.value(intNode(value))) }
    mutating func encode(_ value: UInt) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { array.items.append(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        array.items.append(try encodeChild(
            value, codingPath: codingPath, context: context, depth: depth + 1))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = RefMap()
        array.items.append(.map(child))
        return KeyedEncodingContainer(
            CBORKeyedContainer<NestedKey>(
                codingPath: codingPath, map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let child = RefArray()
        array.items.append(.array(child))
        return CBORUnkeyedContainer(
            codingPath: codingPath, array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _CBOREncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
}

// MARK: - Single value

private struct CBORSingleValueContainer: SingleValueEncodingContainer {
    var codingPath: [CodingKey]
    let sink: (Node) -> Void
    let context: EncodeContext
    /// The depth of the item this container replaces: a single value is that item, not a child.
    let depth: Int

    mutating func encodeNil() throws { sink(.value(.null)) }
    mutating func encode(_ value: Bool) throws { sink(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { sink(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { sink(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { sink(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { sink(.value(intNode(value))) }
    mutating func encode(_ value: UInt) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { sink(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        sink(try encodeChild(value, codingPath: codingPath, context: context, depth: depth))
    }
}
