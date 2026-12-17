import Foundation

/// Decodes deterministic CBOR bytes (from `CBOREncoder`) back into `Decodable` values.
/// Numeric decoding is type-flexible: a CBOR integer satisfies a requested `Double`
/// (so `JSONValue`'s number probing works) and vice-versa where lossless. Bytes are flexible the
/// same way: a byte string (`CBOREncoder.Options.dataAsByteString`, `CBORByteString`) decodes
/// wherever its integer-array form would, so `Data` reads either form at any depth.
///
/// How it reads (OPT-1.1): the input is not copied and no tree of values is built. One pass over the
/// bytes first checks the WHOLE input exactly as `CBORValue.parse` does (same checks, same order,
/// same `CBORParseError`s: truncation, lengths and counts against the bytes that remain, nesting
/// depth, indefinite lengths, unsupported types, UTF-8, trailing bytes), so a malformed item is
/// refused before any of it reaches a `Decodable`. The values are then read from the bytes where
/// they lie: a container is a position in the input, a map's keys are indexed once when its container
/// is made, and an array is walked with a cursor. Collections of 16 items or more are noted during
/// the check (start and end), so that stepping over one never walks it again.
public struct CBORDecoder: Sendable {
    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try data.withUnsafeBytes { raw in
            let context = try DecodeContext(raw)
            // A decoder or container kept past this call would read memory that is gone: they fail instead.
            defer { context.alive = false }
            return try SliceDecoder(context: context, offset: 0, path: .root).decode(T.self)
        }
    }
}

// MARK: - The input, checked

/// Where a value sits in the document, as a coding path built only when something asks for it
/// (an error, `codingPath`): a link to the container it is in, and its key.
private struct PathRef {
    var parent: ContainerNode?
    var key: CodingKey?

    static var root: PathRef { PathRef(parent: nil, key: nil) }

    var array: [CodingKey] {
        var path = parent?.pathArray ?? []
        if let key { path.append(key) }
        return path
    }
}

private struct NodeHeader {
    var path: PathRef
    var count = 0
    /// Some key of the map has a byte that is not ASCII.
    var anyNonASCII = false
    /// Maps of more than `ContainerNode.scanLimit` entries find keys through this, built on first use.
    var lookup: [String: Int]?
}

/// A map being read: the path it has and the index of its entries, in ONE allocation (the entries are
/// the buffer's tail).
private final class ContainerNode: ManagedBuffer<NodeHeader, KeyEntry> {
    static let scanLimit = 16

    static func make(path: PathRef, capacity: Int) -> ContainerNode {
        let buffer = ContainerNode.create(minimumCapacity: max(capacity, 1)) { _ in NodeHeader(path: path) }
        return unsafeDowncast(buffer, to: ContainerNode.self)
    }

    var path: PathRef { header.path }
    /// A map's entries with a text key, in document order. Valid as long as the node is.
    var entries: UnsafeMutablePointer<KeyEntry> { withUnsafeMutablePointerToElements { $0 } }
    var entryCount: Int { header.count }
    var anyNonASCII: Bool {
        get { header.anyNonASCII }
        set { header.anyNonASCII = newValue }
    }
    var lookup: [String: Int]? {
        get { header.lookup }
        set { header.lookup = newValue }
    }

    var pathArray: [CodingKey] { path.array }
    /// The path of an item of this container that is reached by key.
    func child(_ key: CodingKey) -> PathRef { PathRef(parent: self, key: key) }

    func append(_ entry: KeyEntry) {
        (entries + header.count).initialize(to: entry)
        header.count += 1
    }
}

private struct KeyEntry {
    var keyStart: Int
    var keyLength: Int
    var ascii: Bool
    var valueOffset: Int
}

private enum Scalar {
    case unsigned(UInt64)
    case negative(UInt64)
    case float(Double)
    case bool(Bool)
    case null
    case undefined
    case bytes, text, array, map
}

private struct Head {
    var major: UInt8
    var info: UInt8
    /// The argument: a value, a length, a count (0 for the simple values).
    var argument: UInt64
    /// Offset of the first byte after the head.
    var next: Int
}

/// An item the input does not hold: an element of a byte string read as its integer array
/// (`-(1 + byte)`), and the empty map `superDecoder()` of a keyed container hands out.
private let emptyMapOffset = Int.min

private final class DecodeContext {
    let base: UnsafePointer<UInt8>
    let count: Int
    /// False once `decode` has returned: the bytes are no longer there to read.
    var alive = true
    /// Collections of `skipThreshold` items or more: where each starts and ends.
    var skipStarts: [Int] = []
    var skipEnds: [Int] = []
    static let skipThreshold = 16

    init(_ raw: UnsafeRawBufferPointer) throws {
        base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(bitPattern: 16)!
        count = raw.count
        var p = 0
        try scan(&p, depth: 1)
        guard p == count else { throw CBORParseError.trailingBytes }
    }

    // MARK: the check (the logic of CBORValue.parse, without the values)

    private func scan(_ p: inout Int, depth: Int) throws {
        guard p < count else { throw CBORParseError.truncated }
        let initial = base[p]
        let start = p
        p += 1
        let major = initial >> 5
        let info = initial & 0x1f
        switch major {
        case 0, 1:
            _ = try readLength(&p, info: info, major: major)
        case 2:
            let n = try readCount(&p, info: info, major: major, minimumItemBytes: 1)
            p += n
        case 3:
            let n = try readCount(&p, info: info, major: major, minimumItemBytes: 1)
            guard isValidText(p, n) else { throw CBORParseError.invalidUTF8 }
            p += n
        case 4:
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORParseError.nestingTooDeep }
            let n = try readCount(&p, info: info, major: major, minimumItemBytes: 1)
            let slot = n >= Self.skipThreshold ? noteStart(start) : -1
            var i = 0
            while i < n {
                // Small unsigned integers and simple values: the bulk of an integer array.
                if p < count {
                    let b = base[p]
                    if b < 0x18 { p += 1; i += 1; continue }
                    if b == 0x18, p + 1 < count { p += 2; i += 1; continue }
                }
                try scan(&p, depth: depth + 1)
                i += 1
            }
            if slot >= 0 { skipEnds[slot] = p }
        case 5:
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORParseError.nestingTooDeep }
            let n = try readCount(&p, info: info, major: major, minimumItemBytes: 2)
            let slot = n >= Self.skipThreshold ? noteStart(start) : -1
            var i = 0
            while i < n {
                try scan(&p, depth: depth + 1)
                try scan(&p, depth: depth + 1)
                i += 1
            }
            if slot >= 0 { skipEnds[slot] = p }
        case 7:
            switch info {
            case 20, 21, 22, 23: break
            case 25: try need(&p, 2)
            case 26: try need(&p, 4)
            case 27: try need(&p, 8)
            default: throw CBORParseError.unsupportedAdditionalInfo(major: major, info: info)
            }
        default:
            throw CBORParseError.unsupportedAdditionalInfo(major: major, info: info)
        }
    }

    private func noteStart(_ start: Int) -> Int {
        skipStarts.append(start)
        skipEnds.append(start)
        return skipStarts.count - 1
    }

    @inline(__always) private func need(_ p: inout Int, _ k: Int) throws {
        guard count - p >= k else { throw CBORParseError.truncated }
        p += k
    }

    @inline(__always)
    private func readLength(_ p: inout Int, info: UInt8, major: UInt8) throws -> UInt64 {
        switch info {
        case 0..<24:
            return UInt64(info)
        case 24:
            guard count - p >= 1 else { throw CBORParseError.truncated }
            defer { p += 1 }
            return UInt64(base[p])
        case 25:
            guard count - p >= 2 else { throw CBORParseError.truncated }
            defer { p += 2 }
            return UInt64(base[p]) << 8 | UInt64(base[p + 1])
        case 26:
            guard count - p >= 4 else { throw CBORParseError.truncated }
            defer { p += 4 }
            var v: UInt64 = 0
            for i in 0..<4 { v = (v << 8) | UInt64(base[p + i]) }
            return v
        case 27:
            guard count - p >= 8 else { throw CBORParseError.truncated }
            defer { p += 8 }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(base[p + i]) }
            return v
        case 31:
            throw CBORParseError.indefiniteLengthUnsupported
        default:
            throw CBORParseError.unsupportedAdditionalInfo(major: major, info: info)
        }
    }

    /// A string length or an array/map count, refused as `truncated` when the bytes that remain
    /// could not hold that many items of at least `minimumItemBytes` each. A count that passes
    /// therefore fits in `Int` and is no larger than the input justifies.
    @inline(__always)
    private func readCount(
        _ p: inout Int, info: UInt8, major: UInt8, minimumItemBytes: Int
    ) throws -> Int {
        let length = try readLength(&p, info: info, major: major)
        let remaining = count - p
        guard remaining >= 0,
              length <= UInt64(remaining / minimumItemBytes),
              let n = Int(exactly: length)
        else { throw CBORParseError.truncated }
        return n
    }

    // MARK: reading what was checked

    /// The head of the item at `offset`.
    func head(at offset: Int) throws -> Head {
        guard alive else { throw CBORParseError.truncated }
        if offset == emptyMapOffset { return Head(major: 5, info: 0, argument: 0, next: offset) }
        if offset < 0 { return Head(major: 0, info: 0, argument: UInt64(-(offset + 1)), next: offset) }
        guard offset < count else { throw CBORParseError.truncated }
        let initial = base[offset]
        let major = initial >> 5
        let info = initial & 0x1f
        var p = offset + 1
        var argument: UInt64 = 0
        if major == 7 {
            // Floats keep their payload where it lies: `scalar` reads it.
            return Head(major: major, info: info, argument: 0, next: p)
        }
        switch info {
        case 0..<24: argument = UInt64(info)
        case 24:
            guard count - p >= 1 else { throw CBORParseError.truncated }
            argument = UInt64(base[p]); p += 1
        case 25:
            guard count - p >= 2 else { throw CBORParseError.truncated }
            argument = UInt64(base[p]) << 8 | UInt64(base[p + 1]); p += 2
        case 26:
            guard count - p >= 4 else { throw CBORParseError.truncated }
            for i in 0..<4 { argument = (argument << 8) | UInt64(base[p + i]) }
            p += 4
        case 27:
            guard count - p >= 8 else { throw CBORParseError.truncated }
            for i in 0..<8 { argument = (argument << 8) | UInt64(base[p + i]) }
            p += 8
        default:
            throw CBORParseError.unsupportedAdditionalInfo(major: major, info: info)
        }
        return Head(major: major, info: info, argument: argument, next: p)
    }

    /// The offset just past the item at `offset`.
    func end(of offset: Int) throws -> Int {
        let h = try head(at: offset)
        switch h.major {
        case 0, 1: return h.next
        case 2, 3:
            guard h.argument <= UInt64(count - h.next) else { throw CBORParseError.truncated }
            return h.next + Int(h.argument)
        case 4, 5:
            if offset >= 0, h.argument >= UInt64(Self.skipThreshold), let e = noted(offset) { return e }
            var p = h.next
            var items = h.argument
            if h.major == 5 { items = items &* 2 }
            while items > 0 {
                p = try end(of: p)
                items -= 1
            }
            return p
        default:
            // Simple values and floats.
            switch h.info {
            case 25: return h.next + 2
            case 26: return h.next + 4
            case 27: return h.next + 8
            default: return h.next
            }
        }
    }

    /// The end of the collection starting at `offset`, if the check noted it.
    private func noted(_ offset: Int) -> Int? {
        var lo = 0
        var hi = skipStarts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if skipStarts[mid] < offset { lo = mid + 1 } else { hi = mid }
        }
        return lo < skipStarts.count && skipStarts[lo] == offset ? skipEnds[lo] : nil
    }

    func scalar(at offset: Int) throws -> Scalar {
        let h = try head(at: offset)
        switch h.major {
        case 0: return .unsigned(h.argument)
        case 1: return .negative(h.argument)
        case 2: return .bytes
        case 3: return .text
        case 4: return .array
        case 5: return .map
        default:
            switch h.info {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            case 23: return .undefined
            case 25:
                guard count - h.next >= 2 else { throw CBORParseError.truncated }
                return .float(decodeFloat16(UInt16(base[h.next]) << 8 | UInt16(base[h.next + 1])))
            case 26:
                guard count - h.next >= 4 else { throw CBORParseError.truncated }
                var bits: UInt32 = 0
                for i in 0..<4 { bits = (bits << 8) | UInt32(base[h.next + i]) }
                return .float(Double(Float(bitPattern: bits)))
            case 27:
                guard count - h.next >= 8 else { throw CBORParseError.truncated }
                var bits: UInt64 = 0
                for i in 0..<8 { bits = (bits << 8) | UInt64(base[h.next + i]) }
                return .float(Double(bitPattern: bits))
            default:
                throw CBORParseError.unsupportedAdditionalInfo(major: h.major, info: h.info)
            }
        }
    }

    /// What a decoding error says about an item it could not use: the major type and, for a string
    /// or a collection, its length, never its contents.
    func shape(at offset: Int) -> String {
        guard let h = try? head(at: offset) else { return "item" }
        switch h.major {
        case 0: return "unsigned integer"
        case 1: return "negative integer"
        case 2: return "byte string(\(h.argument))"
        case 3:
            // The length of the string as decoded (a byte order mark does not survive decoding).
            if h.next >= 0, h.argument >= 3, h.next + 3 <= count, base[h.next] == 0xEF, base[h.next + 1] == 0xBB,
               base[h.next + 2] == 0xBF
            {
                return "text string(\(string(start: h.next, length: Int(h.argument)).utf8.count))"
            }
            return "text string(\(h.argument))"
        case 4: return "array(\(h.argument))"
        case 5: return "map(\(h.argument))"
        default:
            switch h.info {
            case 20, 21: return "bool"
            case 22: return "null"
            case 23: return "undefined"
            default: return "float"
            }
        }
    }

    func string(start: Int, length: Int) -> String {
        if length >= 3, base[start] == 0xEF, base[start + 1] == 0xBB, base[start + 2] == 0xBF {
            // A byte order mark: whatever Foundation makes of it is what the tree decoder returned.
            let raw = UnsafeBufferPointer(start: base + start, count: length)
            return String(bytes: raw, encoding: .utf8) ?? ""
        }
        return String(decoding: UnsafeBufferPointer(start: base + start, count: length), as: UTF8.self)
    }

    /// UTF-8 the way `String(bytes:encoding: .utf8)` takes it.
    private func isValidText(_ start: Int, _ n: Int) -> Bool {
        if n >= 3, base[start] == 0xEF, base[start + 1] == 0xBB, base[start + 2] == 0xBF {
            return String(bytes: UnsafeBufferPointer(start: base + start, count: n), encoding: .utf8) != nil
        }
        let p = base + start
        var i = 0
        while i < n {
            while i + 8 <= n {
                let w = UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self)
                if w & 0x8080_8080_8080_8080 != 0 { break }
                i += 8
            }
            guard i < n else { break }
            let b = p[i]
            if b < 0x80 { i += 1; continue }
            if b < 0xC2 { return false }
            if b < 0xE0 {
                guard i + 1 < n, p[i + 1] & 0xC0 == 0x80 else { return false }
                i += 2
            } else if b < 0xF0 {
                guard i + 2 < n else { return false }
                let b1 = p[i + 1]
                let lower: UInt8 = b == 0xE0 ? 0xA0 : 0x80
                let upper: UInt8 = b == 0xED ? 0x9F : 0xBF
                guard b1 >= lower, b1 <= upper, p[i + 2] & 0xC0 == 0x80 else { return false }
                i += 3
            } else if b < 0xF5 {
                guard i + 3 < n else { return false }
                let b1 = p[i + 1]
                let lower: UInt8 = b == 0xF0 ? 0x90 : 0x80
                let upper: UInt8 = b == 0xF4 ? 0x8F : 0xBF
                guard b1 >= lower, b1 <= upper, p[i + 2] & 0xC0 == 0x80, p[i + 3] & 0xC0 == 0x80 else {
                    return false
                }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    private func decodeFloat16(_ bits: UInt16) -> Double {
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

// MARK: - JSONValue straight from the bytes

/// What `JSONValue.init(from:)` does with a decoder that can build it directly.
protocol JSONValueSource {
    func decodeJSONValue() throws -> JSONValue
}

private extension DecodeContext {
    /// The `JSONValue` that `JSONValue.init(from:)` makes of the item: null and undefined are `.null`,
    /// numbers (floats and integers of either sign) `.number`, a byte string the array of its bytes,
    /// a map the object of its text-keyed pairs (a later pair for the same key replaces the earlier).
    func jsonValue(at offset: Int) throws -> JSONValue {
        let h = try head(at: offset)
        switch h.major {
        case 0: return .number(Double(h.argument))
        case 1: return .number(-1 - Double(h.argument))
        case 2:
            let n = Int(h.argument)
            var items: [JSONValue] = []
            items.reserveCapacity(n)
            for i in 0..<n { items.append(.number(Double(base[h.next + i]))) }
            return .array(items)
        case 3:
            return .string(string(start: h.next, length: Int(h.argument)))
        case 4:
            let n = Int(h.argument)
            var items: [JSONValue] = []
            items.reserveCapacity(min(n, CBORValue.maximumReservedCapacity))
            var p = h.next
            for _ in 0..<n {
                items.append(try jsonValue(at: p))
                p = try end(of: p)
            }
            return .array(items)
        case 5:
            let n = Int(h.argument)
            var object: [String: JSONValue] = [:]
            object.reserveCapacity(min(n, CBORValue.maximumReservedCapacity))
            var p = h.next
            for _ in 0..<n {
                let kh = try head(at: p)
                let valueOffset = try end(of: p)
                if kh.major == 3 {
                    object[string(start: kh.next, length: Int(kh.argument))] = try jsonValue(at: valueOffset)
                }
                p = try end(of: valueOffset)
            }
            return .object(object)
        default:
            switch try scalar(at: offset) {
            case .bool(let b): return .bool(b)
            case .null, .undefined: return .null
            case .float(let d): return .number(d)
            default: throw CBORParseError.truncated
            }
        }
    }
}

// MARK: - Numeric coercion helpers

private enum CBORNumber {
    static func double(_ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) throws -> Double {
        switch try c.scalar(at: off) {
        case .float(let d): return d
        case .unsigned(let n): return Double(n)
        case .negative(let n): return -1 - Double(n)
        default: throw mismatch(Double.self, c, off, path())
        }
    }

    static func int64(_ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) throws -> Int64 {
        switch try c.scalar(at: off) {
        case .unsigned(let n):
            guard n <= UInt64(Int64.max) else { throw overflow(Int64.self, path()) }
            return Int64(n)
        case .negative(let n):
            guard n <= UInt64(Int64.max) else { throw overflow(Int64.self, path()) }
            return -1 - Int64(n)
        case .float(let d) where d == d.rounded():
            // A whole float in range converts exactly as before; one out of range (1e300, ±inf,
            // 2^63) is an overflow error where `Int64(d)` trapped.
            guard let n = Int64(exactly: d) else { throw overflow(Int64.self, path()) }
            return n
        default:
            throw mismatch(Int64.self, c, off, path())
        }
    }

    static func uint64(_ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) throws -> UInt64 {
        switch try c.scalar(at: off) {
        case .unsigned(let n): return n
        case .float(let d) where d >= 0 && d == d.rounded():
            // `-0.0` passes `d >= 0`; its magnitude converts to 0, as `UInt64(d)` did.
            guard let n = UInt64(exactly: d.magnitude) else { throw overflow(UInt64.self, path()) }
            return n
        default: throw mismatch(UInt64.self, c, off, path())
        }
    }

    /// `int64` narrowed to `T`, an overflow error (never a trap) when it does not fit.
    static func signed<T: FixedWidthInteger & SignedInteger>(
        _ type: T.Type, _ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef
    ) throws -> T {
        guard let n = T(exactly: try int64(c, off, path())) else { throw overflow(T.self, path()) }
        return n
    }

    /// `uint64` narrowed to `T`, an overflow error (never a trap) when it does not fit: a byte
    /// above 255 in a `Data` integer array, for one.
    static func unsigned<T: FixedWidthInteger & UnsignedInteger>(
        _ type: T.Type, _ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef
    ) throws -> T {
        guard let n = T(exactly: try uint64(c, off, path())) else { throw overflow(T.self, path()) }
        return n
    }

    static func mismatch(_ t: Any.Type, _ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) -> DecodingError {
        DecodingError.typeMismatch(
            t, .init(codingPath: path().array, debugDescription: "Cannot decode \(t) from \(c.shape(at: off))"))
    }
    static func overflow(_ t: Any.Type, _ path: @autoclosure () -> PathRef) -> DecodingError {
        DecodingError.dataCorrupted(.init(codingPath: path().array, debugDescription: "\(t) overflow"))
    }

    static func bool(_ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) throws -> Bool {
        guard case .bool(let b) = try c.scalar(at: off) else { throw mismatch(Bool.self, c, off, path()) }
        return b
    }

    static func string(_ c: DecodeContext, _ off: Int, _ path: @autoclosure () -> PathRef) throws -> String {
        let h = try c.head(at: off)
        guard h.major == 3 else { throw mismatch(String.self, c, off, path()) }
        return c.string(start: h.next, length: Int(h.argument))
    }

    static func isNil(_ c: DecodeContext, _ off: Int) throws -> Bool {
        switch try c.scalar(at: off) {
        case .null, .undefined: return true
        default: return false
        }
    }
}

// MARK: - Decoder

private struct SliceDecoder: Decoder, JSONValueSource {
    let context: DecodeContext
    /// Where the item is: an offset into the input, or a synthetic item (see `emptyMapOffset`).
    let offset: Int
    let path: PathRef
    let userInfo: [CodingUserInfoKey: Any] = [:]

    var codingPath: [CodingKey] { path.array }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let h = try context.head(at: offset)
        guard h.major == 5 else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                .init(
                    codingPath: codingPath,
                    debugDescription: "Expected keyed container, got \(context.shape(at: offset))"))
        }
        // Index the entries that have a text key; any other key, and its value, is stepped over.
        let n = Int(h.argument)
        let node = ContainerNode.make(path: path, capacity: n)
        var p = h.next
        for _ in 0..<n {
            let kh = try context.head(at: p)
            let valueOffset = try context.end(of: p)
            if kh.major == 3 {
                let length = Int(kh.argument)
                var ascii = true
                for i in 0..<length where context.base[kh.next + i] >= 0x80 { ascii = false; break }
                if !ascii { node.anyNonASCII = true }
                node.append(KeyEntry(
                    keyStart: kh.next, keyLength: length, ascii: ascii, valueOffset: valueOffset))
            }
            p = try context.end(of: valueOffset)
        }
        return KeyedDecodingContainer(SliceKeyed<Key>(context: context, node: node))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        let h = try context.head(at: offset)
        switch h.major {
        case 4:
            return SliceUnkeyed(
                context: context, path: path, count: Int(h.argument), bytesStart: nil, position: h.next)
        case 2:
            // A byte string read as its integer array, for whoever gets here without `decode`
            // below (`Data(from:)` called directly, or `JSONValue` probing for an array).
            return SliceUnkeyed(
                context: context, path: path, count: Int(h.argument), bytesStart: h.next, position: h.next)
        default:
            throw DecodingError.typeMismatch(
                [Any].self,
                .init(
                    codingPath: codingPath,
                    debugDescription: "Expected unkeyed container, got \(context.shape(at: offset))"))
        }
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        SliceSingleValue(context: context, offset: offset, path: path)
    }

    func decodeJSONValue() throws -> JSONValue { try context.jsonValue(at: offset) }

    /// `T` from this item; every container's generic `decode` comes through here. A byte string
    /// becomes `Data` in one copy, where `Data(from:)` would take it one `UInt8` node at a time; an
    /// integer array becomes `Data` and `[UInt8]` without a decoder per element, and a `JSONValue` is
    /// built from the bytes without the probing `JSONValue(from:)` does. What they return, and what
    /// they throw, is what the general route returned and threw.
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let t: Any.Type = T.self
        if t == String.self {
            return try castBack(CBORNumber.string(context, offset, path), T.self)
        }
        if t == Int.self { return try castBack(CBORNumber.signed(Int.self, context, offset, path), T.self) }
        if t == Double.self { return try castBack(CBORNumber.double(context, offset, path), T.self) }
        if t == Bool.self { return try castBack(CBORNumber.bool(context, offset, path), T.self) }
        if t == UInt8.self { return try castBack(CBORNumber.unsigned(UInt8.self, context, offset, path), T.self) }
        if t == Int64.self { return try castBack(CBORNumber.int64(context, offset, path), T.self) }
        if t == UInt64.self { return try castBack(CBORNumber.uint64(context, offset, path), T.self) }
        if t == Data.self {
            let h = try context.head(at: offset)
            if h.major == 2 || h.major == 4 { return try castBack(try bytesAsData(h), T.self) }
        }
        if t == [UInt8].self {
            let h = try context.head(at: offset)
            if h.major == 4 || h.major == 2 { return try castBack(try bytesAsArray(h), T.self) }
        }
        if t == JSONValue.self { return try castBack(try context.jsonValue(at: offset), T.self) }
        return try T(from: self)
    }

    /// The integer array (or byte string) at `h` written into `out`, each item read the way
    /// `decode(UInt8.self)` reads one.
    private func fillBytes(_ h: Head, into out: UnsafeMutablePointer<UInt8>) throws {
        let n = Int(h.argument)
        if h.major == 2 {
            if n > 0 { memcpy(out, context.base + h.next, n) }
            return
        }
        var p = h.next
        for i in 0..<n {
            let b = context.base[p]
            if b < 0x18 {
                out[i] = b
                p += 1
            } else if b == 0x18, p + 1 < context.count {
                out[i] = context.base[p + 1]
                p += 2
            } else {
                out[i] = try CBORNumber.unsigned(UInt8.self, context, p, path)
                p = try context.end(of: p)
            }
        }
    }

    private func bytesAsData(_ h: Head) throws -> Data {
        let n = Int(h.argument)
        // A byte string is one copy; an integer array is written into the Data directly.
        if h.major == 2 { return Data(bytes: context.base + h.next, count: n) }
        var data = Data(count: n)
        try data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { try fillBytes(h, into: base.assumingMemoryBound(to: UInt8.self)) }
        }
        return data
    }

    private func bytesAsArray(_ h: Head) throws -> [UInt8] {
        let n = Int(h.argument)
        return try [UInt8](unsafeUninitializedCapacity: n) { buffer, initialized in
            if let base = buffer.baseAddress { try fillBytes(h, into: base) }
            initialized = n
        }
    }
}

@inline(__always)
private func castBack<U, T>(_ value: U, _ type: T.Type) throws -> T {
    // Only called after `T.self == U.self`.
    var v = value
    return withUnsafePointer(to: &v) { UnsafeRawPointer($0).load(as: T.self) }
}

// MARK: - Single value

private struct SliceSingleValue: SingleValueDecodingContainer {
    let context: DecodeContext
    let offset: Int
    let path: PathRef

    var codingPath: [CodingKey] { path.array }

    func decodeNil() -> Bool { (try? CBORNumber.isNil(context, offset)) ?? false }
    func decode(_ type: Bool.Type) throws -> Bool { try CBORNumber.bool(context, offset, path) }
    func decode(_ type: String.Type) throws -> String { try CBORNumber.string(context, offset, path) }
    func decode(_ type: Double.Type) throws -> Double { try CBORNumber.double(context, offset, path) }
    func decode(_ type: Float.Type) throws -> Float { Float(try CBORNumber.double(context, offset, path)) }
    func decode(_ type: Int.Type) throws -> Int { try CBORNumber.signed(Int.self, context, offset, path) }
    func decode(_ type: Int8.Type) throws -> Int8 { try CBORNumber.signed(Int8.self, context, offset, path) }
    func decode(_ type: Int16.Type) throws -> Int16 { try CBORNumber.signed(Int16.self, context, offset, path) }
    func decode(_ type: Int32.Type) throws -> Int32 { try CBORNumber.signed(Int32.self, context, offset, path) }
    func decode(_ type: Int64.Type) throws -> Int64 { try CBORNumber.int64(context, offset, path) }
    func decode(_ type: UInt.Type) throws -> UInt { try CBORNumber.unsigned(UInt.self, context, offset, path) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try CBORNumber.unsigned(UInt8.self, context, offset, path) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try CBORNumber.unsigned(UInt16.self, context, offset, path) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try CBORNumber.unsigned(UInt32.self, context, offset, path) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try CBORNumber.uint64(context, offset, path) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try SliceDecoder(context: context, offset: offset, path: path).decode(T.self)
    }
}

// MARK: - Keyed

private struct SliceKeyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let context: DecodeContext
    let node: ContainerNode

    var codingPath: [CodingKey] { node.pathArray }

    var allKeys: [Key] {
        // A container kept past `decode`: the input is gone, so there are no keys to read.
        guard context.alive else { return [] }
        if node.entryCount > ContainerNode.scanLimit {
            return lookup().keys.compactMap { Key(stringValue: $0) }
        }
        // Distinct keys by `String` equality, in document order.
        var seen = Set<String>()
        var keys: [Key] = []
        for i in 0..<node.entryCount {
            let entry = node.entries[i]
            let text = context.string(start: entry.keyStart, length: entry.keyLength)
            if seen.insert(text).inserted, let key = Key(stringValue: text) { keys.append(key) }
        }
        return keys
    }

    /// Key text to the entry that wins (the last of its spelling), for maps too big to scan.
    private func lookup() -> [String: Int] {
        if let table = node.lookup { return table }
        guard context.alive else { return [:] }
        var table: [String: Int] = [:]
        table.reserveCapacity(node.entryCount)
        for i in 0..<node.entryCount {
            let entry = node.entries[i]
            table[context.string(start: entry.keyStart, length: entry.keyLength)] = i
        }
        node.lookup = table
        return table
    }

    /// The value of `key`, the last pair that spells it (`String` equality: canonically equivalent
    /// spellings are one key).
    private func find(_ key: String) -> Int? {
        // A container kept past `decode` finds nothing: the keys it would compare are gone.
        guard context.alive else { return nil }
        let entries = node.entries
        let entryCount = node.entryCount
        if entryCount > ContainerNode.scanLimit {
            return lookup()[key].map { entries[$0].valueOffset }
        }
        // All the map's keys ASCII and this one too: `String` equality is byte equality.
        if !node.anyNonASCII {
            let n = key.utf8.count
            let fast: Int?? = key.utf8.withContiguousStorageIfAvailable { kb -> Int? in
                for b in kb where b >= 0x80 { return nil }
                var i = entryCount - 1
                while i >= 0 {
                    let entry = entries[i]
                    if entry.keyLength == n,
                       n == 0 || (kb[0] == context.base[entry.keyStart]
                           && memcmp(kb.baseAddress!, context.base + entry.keyStart, n) == 0)
                    { return entry.valueOffset }
                    i -= 1
                }
                return -1
            }
            if let fast, let found = fast { return found == -1 ? nil : found }
        }
        var i = entryCount - 1
        while i >= 0 {
            let entry = entries[i]
            if context.string(start: entry.keyStart, length: entry.keyLength) == key { return entry.valueOffset }
            i -= 1
        }
        return nil
    }

    func contains(_ key: Key) -> Bool { find(key.stringValue) != nil }

    private func notFound(_ key: Key) -> DecodingError {
        DecodingError.keyNotFound(
            key, .init(codingPath: codingPath, debugDescription: "No value for \(key.stringValue)"))
    }

    private func valueOffset(_ key: Key) throws -> Int {
        guard let v = find(key.stringValue) else {
            if !context.alive { throw CBORParseError.truncated }
            throw notFound(key)
        }
        return v
    }

    private func sub(_ key: Key) throws -> SliceDecoder {
        SliceDecoder(context: context, offset: try valueOffset(key), path: node.child(key))
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let v = find(key.stringValue) else {
            if !context.alive { throw CBORParseError.truncated }
            return true
        }
        return try CBORNumber.isNil(context, v)
    }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try CBORNumber.bool(context, valueOffset(key), node.child(key))
    }
    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try CBORNumber.string(context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try CBORNumber.double(context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        Float(try CBORNumber.double(context, valueOffset(key), node.child(key)))
    }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try CBORNumber.signed(Int.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try CBORNumber.signed(Int8.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try CBORNumber.signed(Int16.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try CBORNumber.signed(Int32.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try CBORNumber.int64(context, valueOffset(key), node.child(key))
    }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try CBORNumber.unsigned(UInt.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try CBORNumber.unsigned(UInt8.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try CBORNumber.unsigned(UInt16.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try CBORNumber.unsigned(UInt32.self, context, valueOffset(key), node.child(key))
    }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try CBORNumber.uint64(context, valueOffset(key), node.child(key))
    }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try sub(key).decode(T.self) }

    // `decodeIfPresent`: what the protocol's default does (nil when the key is absent or null, the
    // value otherwise), with one lookup of the key instead of three.
    private func present(_ key: Key) throws -> Int? {
        guard let v = find(key.stringValue) else {
            if !context.alive { throw CBORParseError.truncated }
            return nil
        }
        return try CBORNumber.isNil(context, v) ? nil : v
    }
    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? {
        try present(key).map { try CBORNumber.bool(context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? {
        try present(key).map { try CBORNumber.string(context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? {
        try present(key).map { try CBORNumber.double(context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? {
        try present(key).map { Float(try CBORNumber.double(context, $0, node.child(key))) }
    }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? {
        try present(key).map { try CBORNumber.signed(Int.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? {
        try present(key).map { try CBORNumber.signed(Int8.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? {
        try present(key).map { try CBORNumber.signed(Int16.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? {
        try present(key).map { try CBORNumber.signed(Int32.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? {
        try present(key).map { try CBORNumber.int64(context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? {
        try present(key).map { try CBORNumber.unsigned(UInt.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? {
        try present(key).map { try CBORNumber.unsigned(UInt8.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? {
        try present(key).map { try CBORNumber.unsigned(UInt16.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? {
        try present(key).map { try CBORNumber.unsigned(UInt32.self, context, $0, node.child(key)) }
    }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? {
        try present(key).map { try CBORNumber.uint64(context, $0, node.child(key)) }
    }
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        try present(key).map {
            try SliceDecoder(context: context, offset: $0, path: node.child(key)).decode(T.self)
        }
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type, forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        try sub(key).container(keyedBy: NestedKey.self)
    }
    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try sub(key).unkeyedContainer()
    }
    func superDecoder() throws -> Decoder {
        SliceDecoder(context: context, offset: emptyMapOffset, path: node.path)
    }
    func superDecoder(forKey key: Key) throws -> Decoder { try sub(key) }
}

// MARK: - Unkeyed

private struct SliceUnkeyed: UnkeyedDecodingContainer {
    let context: DecodeContext
    let path: PathRef
    let total: Int
    /// For a byte string read as an array: where the bytes start.
    let bytesStart: Int?
    /// Offset of the next item (an array).
    var position: Int
    var currentIndex: Int = 0

    init(context: DecodeContext, path: PathRef, count: Int, bytesStart: Int?, position: Int) {
        self.context = context
        self.path = path
        self.total = count
        self.bytesStart = bytesStart
        self.position = position
    }

    var codingPath: [CodingKey] { path.array }
    var count: Int? { total }
    var isAtEnd: Bool { currentIndex >= total }

    /// The offset of the next item and the container's position moved past it.
    private mutating func nextOffset() throws -> Int {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                Any.self, .init(codingPath: codingPath, debugDescription: "Unkeyed container at end"))
        }
        guard context.alive else { throw CBORParseError.truncated }
        defer { currentIndex += 1 }
        if let bytesStart { return -(1 + Int(context.base[bytesStart + currentIndex])) }
        let item = position
        position = try context.end(of: item)
        return item
    }

    private mutating func next() throws -> SliceDecoder {
        SliceDecoder(context: context, offset: try nextOffset(), path: path)
    }

    mutating func decodeNil() throws -> Bool {
        if isAtEnd { return false }
        if bytesStart == nil, case .null = try context.scalar(at: position) {
            currentIndex += 1
            position = try context.end(of: position)
            return true
        }
        return false
    }
    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let off = try nextOffset(); return try CBORNumber.bool(context, off, path)
    }
    mutating func decode(_ type: String.Type) throws -> String {
        let off = try nextOffset(); return try CBORNumber.string(context, off, path)
    }
    mutating func decode(_ type: Double.Type) throws -> Double {
        let off = try nextOffset(); return try CBORNumber.double(context, off, path)
    }
    mutating func decode(_ type: Float.Type) throws -> Float {
        let off = try nextOffset(); return Float(try CBORNumber.double(context, off, path))
    }
    mutating func decode(_ type: Int.Type) throws -> Int {
        let off = try nextOffset(); return try CBORNumber.signed(Int.self, context, off, path)
    }
    mutating func decode(_ type: Int8.Type) throws -> Int8 {
        let off = try nextOffset(); return try CBORNumber.signed(Int8.self, context, off, path)
    }
    mutating func decode(_ type: Int16.Type) throws -> Int16 {
        let off = try nextOffset(); return try CBORNumber.signed(Int16.self, context, off, path)
    }
    mutating func decode(_ type: Int32.Type) throws -> Int32 {
        let off = try nextOffset(); return try CBORNumber.signed(Int32.self, context, off, path)
    }
    mutating func decode(_ type: Int64.Type) throws -> Int64 {
        let off = try nextOffset(); return try CBORNumber.int64(context, off, path)
    }
    mutating func decode(_ type: UInt.Type) throws -> UInt {
        let off = try nextOffset(); return try CBORNumber.unsigned(UInt.self, context, off, path)
    }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
        let off = try nextOffset(); return try CBORNumber.unsigned(UInt8.self, context, off, path)
    }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
        let off = try nextOffset(); return try CBORNumber.unsigned(UInt16.self, context, off, path)
    }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
        let off = try nextOffset(); return try CBORNumber.unsigned(UInt32.self, context, off, path)
    }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
        let off = try nextOffset(); return try CBORNumber.uint64(context, off, path)
    }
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
