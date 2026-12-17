import Foundation

/// Recursive JSON value — the lenient decode surface for all native CLI payloads.
/// Adapters decode into this rather than rigid Codable structs so unknown fields
/// and unknown shapes never trap (BACKEND_PROTOCOL §1.5).
public enum JSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - Codable

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        // `CBORDecoder` builds the value straight from the bytes; the probing below is for every
        // other decoder (it gives the same value, one failed `try?` at a time).
        if let source = decoder as? JSONValueSource {
            self = try source.decodeJSONValue()
            return
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let bool):
            try container.encode(bool)
        case .number(let number):
            // Preserve integer rendering for whole numbers (token counts, exit codes).
            if number == number.rounded(), number.magnitude < 1e15 {
                try container.encode(Int64(number))
            } else {
                try container.encode(number)
            }
        case .string(let string):
            try container.encode(string)
        case .array(let array):
            try container.encode(array)
        case .object(let object):
            try container.encode(object)
        }
    }
}

// MARK: - Accessors

extension JSONValue {
    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var intValue: Int? {
        // `Int(exactly:)`: a peer-sent 1e300 or infinity is nil, where `Int(n)` trapped.
        if case .number(let n) = self, n == n.rounded() { return Int(exactly: n) }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var isNull: Bool { self == .null }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}

// MARK: - Parsing / serialization

extension JSONValue {
    public init(parsing data: Data) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public init(parsing string: String) throws {
        try self.init(parsing: Data(string.utf8))
    }

    /// Deterministic serialization (sorted keys) — used for golden tests, wire
    /// replies, and always-rule input fingerprints.
    public func canonicalString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    public func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Indented, multi-line serialization for human display (the approval detail body).
    /// Unlike `canonicalString` this is wrapped across lines for readability and never
    /// truncates — the caller is responsible for scrolling, not for clipping.
    public func prettyString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Literals (test/fixture ergonomics)

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

// MARK: - Nesting bound for content shown to the user

/// Free-form content (a tool's input or output, an agent's native event) can nest without limit,
/// but the wire cannot: `CBORDecoder` refuses arrays and maps deeper than
/// `CBORValue.maximumNestingDepth` (64), and `CBOREncoder` throws rather than produce such a
/// frame. Content that is only shown to the user is therefore bounded before it is sent: every
/// subtree that would nest past the bound becomes a string holding that subtree's compact JSON
/// text, so the message still encodes and the content is still there to read. Content a receiver
/// acts on is never bounded; its encode fails out loud instead.
///
/// Depth is counted the way the CBOR parser counts it: a scalar is 0, an array or object is one
/// more than its deepest member (`[]` and `[1]` are 1, `[[1]]` is 2). A value of depth `d` whose
/// top level sits at nesting level `L` of a message reaches level `L + d - 1`.
extension JSONValue {
    /// How deep content shown to the user may nest on the wire. The deepest messages that carry
    /// such content put its top level at level 7 on the mesh, `HostMsg.transcriptChunk` and
    /// `HostMsg.laneFrame` (message map 1, chunk or frame 2, `events` 3, the event 4, its `kind`
    /// 5, an `approvalResolved` decision 6, its `updatedInput` 7), and at level 8 on hydrangead's
    /// local control socket (a `sessionEvents` reply: frame 1, `body` 2, `events` 3, the entry 4,
    /// its `event` 5, `kind` 6, decision 7, `updatedInput` 8). Content up to depth 57 fits the
    /// 64-level limit in all of them; 48 leaves nine levels for an envelope that later wraps one
    /// of them again. Decoded at about 4 KiB of stack per level, the deepest bounded message (55
    /// levels) stays within the budget `CBORValue.maximumNestingDepth` was set for. Content anyone
    /// has seen so far nests a dozen levels or fewer.
    package static let displayNestingLimit = 48

    /// The most UTF-8 bytes of JSON text one replaced subtree keeps; past it the text is cut and
    /// ends in `truncationMarker`.
    static let replacedSubtreeTextLimit = 16 * 1024
    /// The most text all the replaced subtrees of one value keep together, so a value with many
    /// deep branches cannot grow by megabytes. Once spent, a replaced subtree is the marker alone.
    static let replacedTextBudget = 64 * 1024
    /// Ends a replaced subtree's text that was cut short (it is then no longer valid JSON).
    static let truncationMarker = "…[truncated]"

    /// Whether this value nests deeper than `limit` (see the depth rule above). Reads the value
    /// only, allocating nothing; the recursion stops one level past `limit`, so a value nested far
    /// deeper costs at most `limit + 1` stack frames. `limit` is clamped to
    /// `0...CBORValue.maximumNestingDepth`, the only range that means anything on the wire.
    package func nestingDepthExceeds(_ limit: Int) -> Bool {
        exceeds(remaining: Self.clampedNestingLimit(limit))
    }

    /// This value, unchanged, when it nests no deeper than `limit`; otherwise a copy in which each
    /// array or object at level `limit + 1` (the value's own top level being 1) is replaced by a
    /// string of its compact JSON text, cut at `replacedSubtreeTextLimit` bytes and within a
    /// shared `replacedTextBudget`. Members that were already shallow enough are kept as they
    /// are, sharing storage with this value.
    ///
    /// For ordinary content the depth measurement is all that runs: nothing is allocated or
    /// copied. Safe on a value nested arbitrarily deep: measuring and rebuilding recurse at most
    /// `limit + 1` levels, and the text of a replaced subtree is written with an explicit stack.
    /// Nothing here releases a deep tree: the copy is at most `limit` deep, and the deep subtree
    /// it replaced stays owned by this value, to be released where it would have been anyway.
    package func boundingNestingDepth(to limit: Int = JSONValue.displayNestingLimit) -> JSONValue {
        boundingNestingDepthCountingReplacements(to: limit).value
    }

    /// `boundingNestingDepth(to:)`, also telling how many subtrees it replaced (0: the value was
    /// returned as it was, after measuring only).
    func boundingNestingDepthCountingReplacements(
        to limit: Int = JSONValue.displayNestingLimit
    ) -> (value: JSONValue, replacedSubtrees: Int) {
        let limit = Self.clampedNestingLimit(limit)
        guard exceeds(remaining: limit) else { return (self, 0) }
        var budget = ReplacedTextBudget()
        let bounded = replacingSubtrees(level: 1, limit: limit, budget: &budget) ?? self
        return (bounded, budget.replaced)
    }

    /// This value's compact JSON text: no whitespace, keys sorted, slashes unescaped, whole numbers
    /// below 1e15 written as integers (the form `canonicalString` writes; a non-finite number,
    /// which JSON cannot express, is written `null`). Written with an explicit stack, so any depth
    /// is safe, and it stops once the text passes `limit` UTF-8 bytes: the text is then cut at
    /// `limit` (on a character boundary) and ends in `truncationMarker`.
    static func compactJSONText(of root: JSONValue, limit: Int) -> (text: String, truncated: Bool) {
        let limit = max(limit, 0)
        var out: [UInt8] = []
        out.reserveCapacity(min(limit, 4096) + 8)
        var stack: [CompactTextFrame] = []
        var next: JSONValue? = root
        while out.count <= limit {
            if let value = next {
                next = nil
                switch value {
                case .null:
                    out.append(contentsOf: "null".utf8)
                case .bool(let flag):
                    out.append(contentsOf: (flag ? "true" : "false").utf8)
                case .number(let number):
                    appendNumber(number, to: &out)
                case .string(let string):
                    appendQuoted(string, to: &out, limit: limit)
                case .array(let items):
                    out.append(UInt8(ascii: "["))
                    stack.append(.array(items, next: 0))
                case .object(let members):
                    out.append(UInt8(ascii: "{"))
                    stack.append(.object(members.sorted { $0.key < $1.key }, next: 0))
                }
                continue
            }
            guard let frame = stack.popLast() else {
                return (String(decoding: out, as: UTF8.self), false)
            }
            switch frame {
            case .array(let items, let index):
                guard index < items.count else { out.append(UInt8(ascii: "]")); continue }
                if index > 0 { out.append(UInt8(ascii: ",")) }
                stack.append(.array(items, next: index + 1))
                next = items[index]
            case .object(let members, let index):
                guard index < members.count else { out.append(UInt8(ascii: "}")); continue }
                if index > 0 { out.append(UInt8(ascii: ",")) }
                appendQuoted(members[index].key, to: &out, limit: limit)
                out.append(UInt8(ascii: ":"))
                stack.append(.object(members, next: index + 1))
                next = members[index].value
            }
        }
        // Past the limit: keep `limit` bytes, backing off to the start of a UTF-8 sequence.
        var cut = limit
        while cut > 0, out[cut] & 0xC0 == 0x80 { cut -= 1 }
        out.removeSubrange(cut...)
        return (String(decoding: out, as: UTF8.self) + truncationMarker, true)
    }

    // MARK: Internals

    private static func clampedNestingLimit(_ limit: Int) -> Int {
        min(max(limit, 0), CBORValue.maximumNestingDepth)
    }

    /// Depth > `remaining`. Recurses only into collections and stops at `remaining == 0`.
    private func exceeds(remaining: Int) -> Bool {
        switch self {
        case .null, .bool, .number, .string:
            return false
        case .array(let items):
            guard remaining > 0 else { return true }
            for item in items where item.exceeds(remaining: remaining - 1) { return true }
            return false
        case .object(let members):
            guard remaining > 0 else { return true }
            for member in members.values where member.exceeds(remaining: remaining - 1) {
                return true
            }
            return false
        }
    }

    /// The bounded form of this value at nesting level `level`, or nil when nothing in it changed.
    private func replacingSubtrees(
        level: Int, limit: Int, budget: inout ReplacedTextBudget
    ) -> JSONValue? {
        switch self {
        case .null, .bool, .number, .string:
            return nil
        case .array(let items):
            if level > limit { return .string(budget.text(of: self)) }
            var rebuilt: [JSONValue]?
            for index in items.indices {
                guard let replaced = items[index].replacingSubtrees(
                    level: level + 1, limit: limit, budget: &budget)
                else { continue }
                if rebuilt == nil { rebuilt = items }
                rebuilt![index] = replaced
            }
            return rebuilt.map(JSONValue.array)
        case .object(let members):
            if level > limit { return .string(budget.text(of: self)) }
            var rebuilt: [String: JSONValue]?
            // In key order, so which subtrees the shared text budget covers does not depend on
            // the dictionary's per-process hash order.
            for (key, member) in members.sorted(by: { $0.key < $1.key }) {
                guard let replaced = member.replacingSubtrees(
                    level: level + 1, limit: limit, budget: &budget)
                else { continue }
                if rebuilt == nil { rebuilt = members }
                rebuilt![key] = replaced
            }
            return rebuilt.map(JSONValue.object)
        }
    }

    private struct ReplacedTextBudget {
        var remaining = JSONValue.replacedTextBudget
        var replaced = 0

        mutating func text(of subtree: JSONValue) -> String {
            replaced += 1
            let limit = min(JSONValue.replacedSubtreeTextLimit, remaining)
            guard limit > 0 else { return JSONValue.truncationMarker }
            let text = JSONValue.compactJSONText(of: subtree, limit: limit).text
            remaining -= min(text.utf8.count, limit)
            return text
        }
    }

    private enum CompactTextFrame {
        case array([JSONValue], next: Int)
        case object([(key: String, value: JSONValue)], next: Int)
    }

    private static func appendNumber(_ number: Double, to out: inout [UInt8]) {
        if number == number.rounded(), number.magnitude < 1e15 {
            out.append(contentsOf: String(Int64(number)).utf8)
        } else if number.isFinite {
            out.append(contentsOf: "\(number)".utf8)
        } else {
            out.append(contentsOf: "null".utf8)
        }
    }

    /// `string` as a JSON string literal, stopping early once `out` passes `limit` bytes.
    private static func appendQuoted(_ string: String, to out: inout [UInt8], limit: Int) {
        out.append(UInt8(ascii: "\""))
        for byte in string.utf8 {
            if out.count > limit { return }
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"):
                out.append(UInt8(ascii: "\\")); out.append(byte)
            case 0x0A: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "n"))
            case 0x0D: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "r"))
            case 0x09: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "t"))
            case 0x08: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "b"))
            case 0x0C: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "f"))
            case 0x00..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                out.append(contentsOf: "\\u00".utf8)
                out.append(hex[Int(byte >> 4)]); out.append(hex[Int(byte & 0x0F)])
            default:
                out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}
