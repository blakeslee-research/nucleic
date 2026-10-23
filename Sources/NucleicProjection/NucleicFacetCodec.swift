import Foundation
import HydrangeaProtocol

public struct NucleicFacetDiagnostic: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case malformedPayload
    }

    public let hostID: String
    public let key: String
    public let namespace: String
    public let reason: Reason

    public init(hostID: String, key: String, namespace: String, reason: Reason) {
        self.hostID = hostID
        self.key = key
        self.namespace = namespace
        self.reason = reason
    }
}

/// Converts product-owned Codable schemas to and from Hydrangea's opaque JSON carrier.
public enum NucleicFacetCodec {
    public static func encode<Value: Encodable>(_ value: Value) -> JSONValue? {
        // Built in place when it can be, rather than serialized and parsed back once per session
        // per published summary (about 9% of the main thread in the 0.10.2 (1020) samples). The
        // in-place build gives up on anything whose round trip isn't the identity, so the value
        // is the same either way.
        if let built = try? DirectBuild.build(value) { return built }
        return roundTripEncode(value)
    }

    /// The serialize-then-parse encoding. The fallback for whatever `DirectBuild` gives up on,
    /// and the reference its output is tested against.
    static func roundTripEncode<Value: Encodable>(_ value: Value) -> JSONValue? {
        guard let data = try? encoder.encode(value) else { return nil }
        return try? JSONValue(parsing: data)
    }

    /// Builds the `JSONValue` the round trip would produce, without the JSON text. Only values
    /// whose text parses back to exactly what was written are built: strings, bools, integers a
    /// double holds exactly, and finite doubles other than negative zero. Anything else throws
    /// `Unsupported` and the caller takes the round trip: a float, date, data, URL or decimal
    /// (which `JSONEncoder` formats in its own ways), a super encoder, a key written twice, or a
    /// value that encodes nothing.
    enum DirectBuild {
        struct Unsupported: Error {}

        /// Set by the non-throwing parts of the encoder protocols when they meet something the
        /// build doesn't reproduce.
        final class Context {
            var unsupported = false
        }

        final class Node {
            enum Kind { case empty, value, object, array }
            var kind = Kind.empty
            var value = JSONValue.null
            var object: [String: Node] = [:]
            var array: [Node] = []

            init() {}
            init(_ value: JSONValue) {
                kind = .value
                self.value = value
            }

            func resolved() throws -> JSONValue {
                switch kind {
                case .empty: throw Unsupported()
                case .value: return value
                case .object: return .object(try object.mapValues { try $0.resolved() })
                case .array: return .array(try array.map { try $0.resolved() })
                }
            }
        }

        static func build<Value: Encodable>(_ value: Value) throws -> JSONValue {
            let context = Context()
            let root = Node()
            try build(value, into: root, codingPath: [], context: context)
            guard !context.unsupported else { throw Unsupported() }
            return try root.resolved()
        }

        static func build<Value: Encodable>(
            _ value: Value, into node: Node, codingPath: [CodingKey], context: Context
        ) throws {
            if value is Float || value is Date || value is Data || value is URL
                || value is Decimal {
                throw Unsupported()
            }
            try value.encode(to: Writer(node: node, codingPath: codingPath, context: context))
        }

        static func number<Integer: BinaryInteger>(_ value: Integer) throws -> JSONValue {
            // Strictly below 2^53: 2^53 + 1 rounds to 2^53 on the way in, so the bound itself
            // can't tell an exact value from a rounded one.
            let double = Double(value)
            guard double.magnitude < 9_007_199_254_740_992 else { throw Unsupported() }
            return .number(double)
        }

        static func number(_ value: Double) throws -> JSONValue {
            guard value.isFinite, !(value == 0 && value.sign == .minus) else {
                throw Unsupported()
            }
            return .number(value)
        }

        /// Turns `node` into a container of `kind`. A second request for the same kind reuses it,
        /// as `JSONEncoder` does; any other change of shape gives up.
        static func claim(_ node: Node, as kind: Node.Kind, context: Context) {
            if node.kind == .empty {
                node.kind = kind
            } else if node.kind != kind {
                context.unsupported = true
            }
        }

        struct Writer: Encoder {
            let node: Node
            let codingPath: [CodingKey]
            let context: Context
            var userInfo: [CodingUserInfoKey: Any] { [:] }

            func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
                claim(node, as: .object, context: context)
                return KeyedEncodingContainer(
                    Keyed<Key>(node: node, codingPath: codingPath, context: context))
            }

            func unkeyedContainer() -> UnkeyedEncodingContainer {
                claim(node, as: .array, context: context)
                return Unkeyed(node: node, codingPath: codingPath, context: context)
            }

            func singleValueContainer() -> SingleValueEncodingContainer {
                Single(node: node, codingPath: codingPath, context: context)
            }
        }

        struct Keyed<Key: CodingKey>: KeyedEncodingContainerProtocol {
            let node: Node
            let codingPath: [CodingKey]
            let context: Context

            private func child(for key: Key) throws -> Node {
                guard node.object[key.stringValue] == nil else { throw Unsupported() }
                let slot = Node()
                node.object[key.stringValue] = slot
                return slot
            }

            private func put(_ value: JSONValue, for key: Key) throws {
                let slot = try child(for: key)
                slot.kind = .value
                slot.value = value
            }

            mutating func encodeNil(forKey key: Key) throws { try put(.null, for: key) }
            mutating func encode(_ value: Bool, forKey key: Key) throws { try put(.bool(value), for: key) }
            mutating func encode(_ value: String, forKey key: Key) throws { try put(.string(value), for: key) }
            mutating func encode(_ value: Double, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: Float, forKey key: Key) throws { throw Unsupported() }
            mutating func encode(_ value: Int, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: Int8, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: Int16, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: Int32, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: Int64, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: UInt, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: UInt8, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: UInt16, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: UInt32, forKey key: Key) throws { try put(number(value), for: key) }
            mutating func encode(_ value: UInt64, forKey key: Key) throws { try put(number(value), for: key) }

            mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
                try build(value, into: child(for: key), codingPath: codingPath + [key], context: context)
            }

            mutating func nestedContainer<NestedKey: CodingKey>(
                keyedBy keyType: NestedKey.Type, forKey key: Key
            ) -> KeyedEncodingContainer<NestedKey> {
                let nested = nestedNode(for: key, as: .object)
                return KeyedEncodingContainer(
                    Keyed<NestedKey>(node: nested, codingPath: codingPath + [key], context: context))
            }

            mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
                Unkeyed(
                    node: nestedNode(for: key, as: .array), codingPath: codingPath + [key],
                    context: context)
            }

            mutating func superEncoder() -> Encoder {
                context.unsupported = true
                return Writer(node: Node(), codingPath: codingPath, context: context)
            }

            mutating func superEncoder(forKey key: Key) -> Encoder {
                context.unsupported = true
                return Writer(node: Node(), codingPath: codingPath + [key], context: context)
            }

            private func nestedNode(for key: Key, as kind: Node.Kind) -> Node {
                guard let nested = try? child(for: key) else {
                    context.unsupported = true
                    return Node()
                }
                nested.kind = kind
                return nested
            }
        }

        struct Unkeyed: UnkeyedEncodingContainer {
            let node: Node
            let codingPath: [CodingKey]
            let context: Context
            var count: Int { node.array.count }

            private func append(_ value: JSONValue) { node.array.append(Node(value)) }

            private func appendNode(_ kind: Node.Kind = .empty) -> Node {
                let child = Node()
                child.kind = kind
                node.array.append(child)
                return child
            }

            private var nextPath: [CodingKey] { codingPath + [IndexKey(intValue: count)] }

            mutating func encodeNil() throws { append(.null) }
            mutating func encode(_ value: Bool) throws { append(.bool(value)) }
            mutating func encode(_ value: String) throws { append(.string(value)) }
            mutating func encode(_ value: Double) throws { append(try number(value)) }
            mutating func encode(_ value: Float) throws { throw Unsupported() }
            mutating func encode(_ value: Int) throws { append(try number(value)) }
            mutating func encode(_ value: Int8) throws { append(try number(value)) }
            mutating func encode(_ value: Int16) throws { append(try number(value)) }
            mutating func encode(_ value: Int32) throws { append(try number(value)) }
            mutating func encode(_ value: Int64) throws { append(try number(value)) }
            mutating func encode(_ value: UInt) throws { append(try number(value)) }
            mutating func encode(_ value: UInt8) throws { append(try number(value)) }
            mutating func encode(_ value: UInt16) throws { append(try number(value)) }
            mutating func encode(_ value: UInt32) throws { append(try number(value)) }
            mutating func encode(_ value: UInt64) throws { append(try number(value)) }

            mutating func encode<T: Encodable>(_ value: T) throws {
                let path = nextPath
                try build(value, into: appendNode(), codingPath: path, context: context)
            }

            mutating func nestedContainer<NestedKey: CodingKey>(
                keyedBy keyType: NestedKey.Type
            ) -> KeyedEncodingContainer<NestedKey> {
                let path = nextPath
                return KeyedEncodingContainer(
                    Keyed<NestedKey>(node: appendNode(.object), codingPath: path, context: context))
            }

            mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
                let path = nextPath
                return Unkeyed(node: appendNode(.array), codingPath: path, context: context)
            }

            mutating func superEncoder() -> Encoder {
                context.unsupported = true
                return Writer(node: Node(), codingPath: nextPath, context: context)
            }
        }

        struct Single: SingleValueEncodingContainer {
            let node: Node
            let codingPath: [CodingKey]
            let context: Context

            private func put(_ value: JSONValue) throws {
                guard node.kind == .empty else { throw Unsupported() }
                node.kind = .value
                node.value = value
            }

            mutating func encodeNil() throws { try put(.null) }
            mutating func encode(_ value: Bool) throws { try put(.bool(value)) }
            mutating func encode(_ value: String) throws { try put(.string(value)) }
            mutating func encode(_ value: Double) throws { try put(number(value)) }
            mutating func encode(_ value: Float) throws { throw Unsupported() }
            mutating func encode(_ value: Int) throws { try put(number(value)) }
            mutating func encode(_ value: Int8) throws { try put(number(value)) }
            mutating func encode(_ value: Int16) throws { try put(number(value)) }
            mutating func encode(_ value: Int32) throws { try put(number(value)) }
            mutating func encode(_ value: Int64) throws { try put(number(value)) }
            mutating func encode(_ value: UInt) throws { try put(number(value)) }
            mutating func encode(_ value: UInt8) throws { try put(number(value)) }
            mutating func encode(_ value: UInt16) throws { try put(number(value)) }
            mutating func encode(_ value: UInt32) throws { try put(number(value)) }
            mutating func encode(_ value: UInt64) throws { try put(number(value)) }

            mutating func encode<T: Encodable>(_ value: T) throws {
                guard node.kind == .empty else { throw Unsupported() }
                try build(value, into: node, codingPath: codingPath, context: context)
            }
        }

        struct IndexKey: CodingKey {
            let intValue: Int?
            var stringValue: String { "Index \(intValue ?? 0)" }
            init(intValue: Int) { self.intValue = intValue }
            init?(stringValue: String) { nil }
        }
    }

    public static func decode<Value: Decodable>(
        _ type: Value.Type = Value.self,
        from facets: [String: JSONValue]?,
        namespace: String,
        hostID: String = "",
        key: String = ""
    ) -> (value: Value?, diagnostic: NucleicFacetDiagnostic?) {
        guard let value = facets?[namespace] else { return (nil, nil) }
        do {
            // Decoded in place. Round-tripping through `JSONEncoder` + `JSONDecoder` re-serialized
            // and re-parsed an already-parsed tree once per session, per project and per host on
            // every fold — about half the fold's main-thread cost in the 0.8.1 (999) hang samples.
            return (try decoder.decode(type, from: value), nil)
        } catch {
            return (
                nil,
                NucleicFacetDiagnostic(
                    hostID: hostID, key: key, namespace: namespace,
                    reason: .malformedPayload))
        }
    }

    public static func setting<Value: Encodable>(
        _ value: Value,
        namespace: String,
        in facets: [String: JSONValue]? = nil
    ) -> [String: JSONValue] {
        var result = facets ?? [:]
        if let encoded = encode(value) { result[namespace] = encoded }
        return result
    }

    /// Shared, not computed: these were `var`s, so every facet encode/decode in the fold allocated
    /// and configured a fresh coder before doing any work. Both are stateless once configured.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder = JSONValueDecoder()
}

extension SessionSummary {
    /// Strict facet access. An absent or malformed namespace remains unknown.
    public var nucleicFacet: NucleicSessionFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.session).value
    }

    /// One-release dual-emit compatibility path. Remove after the supported upgrade window.
    public func nucleicFacet(legacyFallback: Bool) -> NucleicSessionFacet? {
        guard legacyFallback else { return nucleicFacet }
        guard appFacets?[NucleicFacetNamespace.session] == nil else { return nucleicFacet }
        let legacyOrchestra = Self.isLegacyOrchestraEffort(effort)
        return NucleicSessionFacet(
            orchestra: legacyOrchestra,
            autoShip: autoShip,
            routedLevel: routedLevel,
            routedPurpose: routedPurpose)
    }

    private static func isLegacyOrchestraEffort(_ effort: String?) -> Bool {
        guard let normalized = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        let base = normalized.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init)
        return base == "orchestra" || base == "ultracode"
    }
}

extension WireProject {
    /// Strict facet access. An absent or malformed namespace remains unknown.
    public var nucleicFacet: NucleicProjectFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.project).value
    }

    /// One-release dual-emit compatibility path. Remove after the supported upgrade window.
    public func nucleicFacet(legacyFallback: Bool) -> NucleicProjectFacet? {
        guard legacyFallback else { return nucleicFacet }
        guard appFacets?[NucleicFacetNamespace.project] == nil else { return nucleicFacet }
        return NucleicProjectFacet(
            isNucleicControlled: isNucleicControlled,
            nvrsionActive: nvrsionActive)
    }
}

extension HostInfo {
    public var nucleicFacet: NucleicPeerFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.projection).value
    }
}
