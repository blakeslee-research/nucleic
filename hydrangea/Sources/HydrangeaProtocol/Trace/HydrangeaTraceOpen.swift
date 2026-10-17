import Foundation

/// An enum value as the trace stores it: one this build knows, or the verbatim spelling of one a
/// newer writer added (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1.3, "open kinds"). Encodes as the
/// bare raw string either way, so an older node re-encodes a newer node's value byte for byte.
public enum HydrangeaTraceOpen<Known>: Sendable, Hashable, Codable
where Known: RawRepresentable & Sendable & Hashable, Known.RawValue == String {
    case known(Known)
    case unknown(String)

    public init(_ known: Known) { self = .known(known) }

    public init(rawValue: String) {
        if let known = Known(rawValue: rawValue) {
            self = .known(known)
        } else {
            self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .known(let known): known.rawValue
        case .unknown(let raw): raw
        }
    }

    /// The value this build knows, or nil for a newer writer's spelling.
    public var known: Known? {
        if case .known(let known) = self { return known }
        return nil
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func == (lhs: HydrangeaTraceOpen, rhs: Known) -> Bool { lhs.known == rhs }
    public static func != (lhs: HydrangeaTraceOpen, rhs: Known) -> Bool { lhs.known != rhs }
}

/// An optional open value against a known one: nil matches nothing.
public func == <Known>(lhs: HydrangeaTraceOpen<Known>?, rhs: Known) -> Bool {
    lhs?.known == rhs
}

public func != <Known>(lhs: HydrangeaTraceOpen<Known>?, rhs: Known) -> Bool {
    lhs?.known != rhs
}

/// A JSON value kept for re-encoding, not for reading: the payload of a body type this build does
/// not know (§1.3). Unlike `JSONValue` it keeps integers as integers (a `UInt64` sequence number
/// above 2^53 survives), so a newer writer's event re-encodes byte for byte through `ProtocolJSON`,
/// whose sorted keys are the canonical order every trace writer emits.
public indirect enum HydrangeaTraceRawJSON: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([HydrangeaTraceRawJSON])
    case object([String: HydrangeaTraceRawJSON])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .int(int)
        } else if let uint = try? container.decode(UInt64.self) {
            self = .uint(uint)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([HydrangeaTraceRawJSON].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: HydrangeaTraceRawJSON].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .uint(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}
