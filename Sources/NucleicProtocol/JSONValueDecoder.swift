import Foundation

/// Decodes a `Decodable` value straight out of an in-memory ``JSONValue``.
///
/// The obvious alternative — re-serializing the value with `JSONEncoder` and handing the bytes to
/// `JSONDecoder` — pays for a full serialize plus a full parse of a tree that is *already parsed*.
/// `NucleicFacetCodec` did exactly that once per session, per project and per host on every
/// projection publish, which made it roughly half the fold's main-thread cost in the 0.8.1 (999)
/// hang samples. This walks the tree in place instead: no `Data`, no second parse, no per-call
/// coder allocation.
///
/// Decoding semantics match `JSONDecoder`'s defaults for the shapes a facet can hold: `.null` is
/// nil, numbers convert to integers only when exact, and a mismatched case throws
/// `DecodingError.typeMismatch` rather than coercing. It does not implement date/data strategies or
/// `userInfo` — facets are plain trees of bools, numbers, strings and nested objects, and anything
/// needing more should keep using `JSONDecoder`.
public struct JSONValueDecoder: Sendable {
    public init() {}

    public func decode<T: Decodable>(_ type: T.Type = T.self, from value: JSONValue) throws -> T {
        try T(from: JSONValueDecoding(value: value, codingPath: []))
    }
}

extension JSONValue {
    /// Decode this value in place. See ``JSONValueDecoder`` for why this exists.
    public func decoded<T: Decodable>(as type: T.Type = T.self) throws -> T {
        try JSONValueDecoder().decode(type, from: self)
    }
}

// MARK: - Decoder

private struct JSONValueDecoding: Decoder {
    let value: JSONValue
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws
        -> KeyedDecodingContainer<Key>
    {
        guard case .object(let object) = value else {
            throw JSONValueDecoding.mismatch([String: JSONValue].self, value, codingPath)
        }
        return KeyedDecodingContainer(
            JSONValueKeyedContainer<Key>(object: object, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard case .array(let array) = value else {
            throw JSONValueDecoding.mismatch([JSONValue].self, value, codingPath)
        }
        return JSONValueUnkeyedContainer(array: array, codingPath: codingPath)
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        JSONValueSingleValueContainer(value: value, codingPath: codingPath)
    }

    /// `JSONDecoder` names the concrete JSON kind it found, and matching that keeps the message a
    /// reader already knows how to parse.
    static func mismatch(
        _ expected: Any.Type, _ found: JSONValue, _ path: [any CodingKey]
    ) -> DecodingError {
        let description: String
        switch found {
        case .null: description = "null"
        case .bool: description = "a boolean"
        case .number: description = "a number"
        case .string: description = "a string"
        case .array: description = "an array"
        case .object: description = "an object"
        }
        return DecodingError.typeMismatch(
            expected,
            DecodingError.Context(
                codingPath: path,
                debugDescription: "Expected to decode \(expected) but found \(description)."))
    }
}

// MARK: - Unboxing

private enum JSONValueUnbox {
    static func bool(_ value: JSONValue, _ path: [any CodingKey]) throws -> Bool {
        guard case .bool(let bool) = value else {
            throw JSONValueDecoding.mismatch(Bool.self, value, path)
        }
        return bool
    }

    static func string(_ value: JSONValue, _ path: [any CodingKey]) throws -> String {
        guard case .string(let string) = value else {
            throw JSONValueDecoding.mismatch(String.self, value, path)
        }
        return string
    }

    static func double(_ value: JSONValue, _ path: [any CodingKey]) throws -> Double {
        guard case .number(let number) = value else {
            throw JSONValueDecoding.mismatch(Double.self, value, path)
        }
        return number
    }

    static func float(_ value: JSONValue, _ path: [any CodingKey]) throws -> Float {
        Float(try double(value, path))
    }

    /// Integers come out of a `Double` payload, so a fractional or out-of-range source is a value
    /// error rather than a silent truncation — the same line `JSONDecoder` draws.
    static func integer<T: FixedWidthInteger>(
        _ type: T.Type, _ value: JSONValue, _ path: [any CodingKey]
    ) throws -> T {
        let number = try double(value, path)
        guard number == number.rounded(), let converted = T(exactly: number) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: path,
                    debugDescription: "Number \(number) is not representable as \(type)."))
        }
        return converted
    }
}

// MARK: - Keyed container

private struct JSONValueKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let object: [String: JSONValue]
    let codingPath: [any CodingKey]

    var allKeys: [Key] { object.keys.compactMap(Key.init(stringValue:)) }

    func contains(_ key: Key) -> Bool { object[key.stringValue] != nil }

    private func path(_ key: Key) -> [any CodingKey] { codingPath + [key] }

    private func value(_ key: Key) throws -> JSONValue {
        guard let value = object[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "No value associated with key \(key.stringValue)."))
        }
        return value
    }

    func decodeNil(forKey key: Key) throws -> Bool { try value(key) == .null }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try JSONValueUnbox.bool(value(key), path(key))
    }
    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try JSONValueUnbox.string(value(key), path(key))
    }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try JSONValueUnbox.double(value(key), path(key))
    }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        try JSONValueUnbox.float(value(key), path(key))
    }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try JSONValueUnbox.integer(type, value(key), path(key))
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        if type == JSONValue.self, let raw = try value(key) as? T { return raw }
        return try T(from: JSONValueDecoding(value: value(key), codingPath: path(key)))
    }

    func nestedContainer<Nested: CodingKey>(
        keyedBy type: Nested.Type, forKey key: Key
    ) throws -> KeyedDecodingContainer<Nested> {
        try JSONValueDecoding(value: value(key), codingPath: path(key)).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try JSONValueDecoding(value: value(key), codingPath: path(key)).unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        JSONValueDecoding(value: .object(object), codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        JSONValueDecoding(value: try value(key), codingPath: path(key))
    }
}

// MARK: - Unkeyed container

private struct JSONValueUnkeyedContainer: UnkeyedDecodingContainer {
    let array: [JSONValue]
    let codingPath: [any CodingKey]
    var currentIndex = 0

    var count: Int? { array.count }
    var isAtEnd: Bool { currentIndex >= array.count }

    private var indexPath: [any CodingKey] { codingPath + [JSONValueIndexKey(currentIndex)] }

    private mutating func next() throws -> JSONValue {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                JSONValue.self,
                DecodingError.Context(
                    codingPath: indexPath, debugDescription: "Unkeyed container is at end."))
        }
        defer { currentIndex += 1 }
        return array[currentIndex]
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd, array[currentIndex] == .null else { return false }
        currentIndex += 1
        return true
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let path = indexPath
        return try JSONValueUnbox.bool(next(), path)
    }
    mutating func decode(_ type: String.Type) throws -> String {
        let path = indexPath
        return try JSONValueUnbox.string(next(), path)
    }
    mutating func decode(_ type: Double.Type) throws -> Double {
        let path = indexPath
        return try JSONValueUnbox.double(next(), path)
    }
    mutating func decode(_ type: Float.Type) throws -> Float {
        let path = indexPath
        return try JSONValueUnbox.float(next(), path)
    }
    mutating func decode(_ type: Int.Type) throws -> Int {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: Int8.Type) throws -> Int8 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: Int16.Type) throws -> Int16 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: Int32.Type) throws -> Int32 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: Int64.Type) throws -> Int64 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: UInt.Type) throws -> UInt {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
        let path = indexPath
        return try JSONValueUnbox.integer(type, next(), path)
    }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let path = indexPath
        let value = try next()
        if type == JSONValue.self, let raw = value as? T { return raw }
        return try T(from: JSONValueDecoding(value: value, codingPath: path))
    }

    mutating func nestedContainer<Nested: CodingKey>(
        keyedBy type: Nested.Type
    ) throws -> KeyedDecodingContainer<Nested> {
        let path = indexPath
        return try JSONValueDecoding(value: next(), codingPath: path).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let path = indexPath
        return try JSONValueDecoding(value: next(), codingPath: path).unkeyedContainer()
    }

    mutating func superDecoder() throws -> any Decoder {
        let path = indexPath
        return JSONValueDecoding(value: try next(), codingPath: path)
    }
}

// MARK: - Single value container

private struct JSONValueSingleValueContainer: SingleValueDecodingContainer {
    let value: JSONValue
    let codingPath: [any CodingKey]

    func decodeNil() -> Bool { value == .null }

    func decode(_ type: Bool.Type) throws -> Bool { try JSONValueUnbox.bool(value, codingPath) }
    func decode(_ type: String.Type) throws -> String {
        try JSONValueUnbox.string(value, codingPath)
    }
    func decode(_ type: Double.Type) throws -> Double {
        try JSONValueUnbox.double(value, codingPath)
    }
    func decode(_ type: Float.Type) throws -> Float { try JSONValueUnbox.float(value, codingPath) }
    func decode(_ type: Int.Type) throws -> Int {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: Int8.Type) throws -> Int8 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: Int16.Type) throws -> Int16 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: Int32.Type) throws -> Int32 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: Int64.Type) throws -> Int64 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: UInt.Type) throws -> UInt {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: UInt8.Type) throws -> UInt8 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: UInt16.Type) throws -> UInt16 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: UInt32.Type) throws -> UInt32 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }
    func decode(_ type: UInt64.Type) throws -> UInt64 {
        try JSONValueUnbox.integer(type, value, codingPath)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if type == JSONValue.self, let raw = value as? T { return raw }
        return try T(from: JSONValueDecoding(value: value, codingPath: codingPath))
    }
}

// MARK: - Support

private struct JSONValueIndexKey: CodingKey {
    let intValue: Int?
    var stringValue: String { "Index \(intValue ?? 0)" }

    init(_ index: Int) { intValue = index }
    init?(intValue: Int) { self.intValue = intValue }
    init?(stringValue: String) { return nil }
}
