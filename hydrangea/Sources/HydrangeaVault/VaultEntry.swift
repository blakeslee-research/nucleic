import Foundation
import HydrangeaProtocol

// The canonical vault entry (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.2).
//
// Redaction is part of the type contract. Every type here that holds a secret, a TOTP seed, a
// history value, a username or a label (labels are sensitive too: they say which services a user
// has) prints, reflects and dumps as at most the entry id and version. Decoding errors raised by
// these types name a field, never a value. The module has no logging calls at all.

// MARK: - Clock

/// The hybrid logical clock of an entry's last change: wall milliseconds, a counter ordering the
/// writes of one millisecond, and the writing device. Ordered by `(ms, counter, deviceID)`.
public struct VaultEntryClock: Sendable, Codable, Hashable, Comparable {
    public var ms: Int64
    public var counter: Int
    public var deviceID: String

    public init(ms: Int64, counter: Int = 0, deviceID: String) {
        self.ms = ms
        self.counter = counter
        self.deviceID = deviceID
    }

    /// The bounds `SharedStateClock` applies to a received stamp: nothing negative, a counter
    /// within `SharedStateClock.maxCounter`, and no more than `SharedStateClock.maxSkewMS` ahead
    /// of `nowMS`.
    public func isWithinBounds(nowMS: Int64) -> Bool {
        SharedStateClock(ms: ms, counter: counter).isWithinBounds(nowMS: nowMS)
    }

    public static func < (a: VaultEntryClock, b: VaultEntryClock) -> Bool {
        (a.ms, a.counter, a.deviceID) < (b.ms, b.counter, b.deviceID)
    }
}

// MARK: - Kind

/// What an entry is. An open set: a value this build does not know decodes, round-trips
/// unchanged and is simply not one of the named kinds.
public struct VaultEntryKind: RawRepresentable, Sendable, Codable, Hashable {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let webLogin = VaultEntryKind(rawValue: "webLogin")
    public static let appLogin = VaultEntryKind(rawValue: "appLogin")
    public static let apiToken = VaultEntryKind(rawValue: "apiToken")
    public static let totpSeed = VaultEntryKind(rawValue: "totpSeed")
    public static let secret = VaultEntryKind(rawValue: "secret")

    /// The kinds this build knows.
    public static let known: [VaultEntryKind] = [.webLogin, .appLogin, .apiToken, .totpSeed, .secret]

    public var isKnown: Bool { Self.known.contains(self) }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Secret

/// The secret of an entry. On the wire it is an object with exactly one key, the field name:
/// `{"password":"…"}`, `{"token":"…"}` or `{"value":"…"}`. UTF-8, at most
/// ``VaultSecret/maxValueBytes`` bytes (checked by `VaultEntryCodec.validate`).
public struct VaultSecret: Sendable, Equatable {
    public enum Field: String, Sendable, CaseIterable {
        case password, token, value
    }

    /// The largest secret accepted, in UTF-8 bytes (plan §3.2: 4 KiB).
    public static let maxValueBytes = 4096

    public var field: Field
    public var value: String

    public init(field: Field, value: String) {
        self.field = field
        self.value = value
    }

    public static func password(_ value: String) -> VaultSecret { .init(field: .password, value: value) }
    public static func token(_ value: String) -> VaultSecret { .init(field: .token, value: value) }
    public static func value(_ value: String) -> VaultSecret { .init(field: .value, value: value) }
}

extension VaultSecret: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: VaultAnyKey.self)
        let keys = container.allKeys
        guard keys.count == 1, let key = keys.first, let field = Field(rawValue: key.stringValue)
        else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: container.codingPath,
                    debugDescription:
                        "field secret must hold exactly one of password, token, value"))
        }
        self.init(field: field, value: try container.decode(String.self, forKey: key))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: VaultAnyKey.self)
        try container.encode(value, forKey: VaultAnyKey(field.rawValue))
    }
}

extension VaultSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "VaultSecret(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

// MARK: - TOTP

/// A TOTP seed. V1 stores it; nothing in V1 generates codes.
public struct VaultTOTP: Sendable, Equatable {
    public enum Algorithm: String, Sendable, CaseIterable {
        case sha1, sha256, sha512
    }

    /// RFC 4648 base32 (`A-Z`, `2-7`, optional trailing `=`; lowercase accepted).
    public var seedBase32: String
    public var algorithm: Algorithm
    /// 6 or 8.
    public var digits: Int
    /// Seconds; 30 by default.
    public var period: Int

    public init(seedBase32: String, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30) {
        self.seedBase32 = seedBase32
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
    }
}

extension VaultTOTP: Codable {
    private enum CodingKeys: String, CodingKey {
        case seedBase32, algorithm, digits, period
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .algorithm)
        guard let algorithm = Algorithm(rawValue: raw) else {
            throw vaultUnsupportedValue(container.codingPath + [CodingKeys.algorithm], "algorithm")
        }
        self.init(
            seedBase32: try container.decode(String.self, forKey: .seedBase32),
            algorithm: algorithm,
            digits: try container.decode(Int.self, forKey: .digits),
            period: try container.decode(Int.self, forKey: .period))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seedBase32, forKey: .seedBase32)
        try container.encode(algorithm.rawValue, forKey: .algorithm)
        try container.encode(digits, forKey: .digits)
        try container.encode(period, forKey: .period)
    }
}

extension VaultTOTP: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "VaultTOTP(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

// MARK: - Delivery

/// A device that holds a sealed copy of the entry.
public struct VaultDelivery: Sendable, Codable, Hashable {
    public var deviceID: String
    /// Accept widenings to this device without a prompt (plan §3.3; default off).
    public var autoAccept: Bool

    public init(deviceID: String, autoAccept: Bool = false) {
        self.deviceID = deviceID
        self.autoAccept = autoAccept
    }
}

// MARK: - Grant

/// Who may fill the entry, where, and how.
public struct VaultGrant: Sendable, Equatable {
    public enum Mode: String, Sendable, CaseIterable {
        /// Fills without asking while the grant lease is live.
        case standing
        /// Every fill raises an approval.
        case perUse
        /// The kill switch: nothing fills.
        case disabled
    }

    /// Executor assurance tiers (plan §3.6). `A` is the strongest. Ordered `A < B < C`, so a
    /// *larger* tier is a *weaker* one: an executor at tier `t` meets `minTier` when
    /// `t <= minTier`.
    public enum Tier: String, Sendable, CaseIterable, Comparable {
        case A, B, C

        private var rank: Int {
            switch self {
            case .A: 0
            case .B: 1
            case .C: 2
            }
        }

        public static func < (a: Tier, b: Tier) -> Bool { a.rank < b.rank }
    }

    public var mode: Mode
    /// Device IDs where a broker may fill.
    public var devices: [String]
    /// Executor classes or executor IDs allowed to fill.
    public var executors: [String]
    /// The weakest tier allowed; default `B` (plan §10 Q1).
    public var minTier: Tier
    /// Tool-endpoint identities allowed to ask. `nil` places no restriction; a list (even an
    /// empty one) admits only its members, and a fill that names no product is refused.
    public var products: [String]?

    public init(
        mode: Mode = .perUse,
        devices: [String] = [],
        executors: [String] = [],
        minTier: Tier = .B,
        products: [String]? = nil
    ) {
        self.mode = mode
        self.devices = devices
        self.executors = executors
        self.minTier = minTier
        self.products = products
    }
}

extension VaultGrant: Codable {
    private enum CodingKeys: String, CodingKey {
        case mode, devices, executors, minTier, products
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawMode = try container.decode(String.self, forKey: .mode)
        guard let mode = Mode(rawValue: rawMode) else {
            throw vaultUnsupportedValue(container.codingPath + [CodingKeys.mode], "mode")
        }
        let rawTier = try container.decode(String.self, forKey: .minTier)
        guard let tier = Tier(rawValue: rawTier) else {
            throw vaultUnsupportedValue(container.codingPath + [CodingKeys.minTier], "minTier")
        }
        self.init(
            mode: mode,
            devices: try container.decode([String].self, forKey: .devices),
            executors: try container.decode([String].self, forKey: .executors),
            minTier: tier,
            products: try container.decodeIfPresent([String].self, forKey: .products))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode.rawValue, forKey: .mode)
        try container.encode(devices, forKey: .devices)
        try container.encode(executors, forKey: .executors)
        try container.encode(minTier.rawValue, forKey: .minTier)
        try container.encodeIfPresent(products, forKey: .products)
    }
}

// MARK: - Limits

/// A recurring local-time window in which fills are allowed.
///
/// `weekdays` are ISO weekdays, 1 = Monday … 7 = Sunday. `startMinute` and `endMinute` are
/// minutes of the day in `timeZone` (an IANA identifier such as `Europe/Berlin`); the start is
/// inclusive and the end exclusive, so `endMinute` may be 1440. A window whose end is before its
/// start wraps past midnight: it opens on a listed weekday at `startMinute` and closes on the next
/// day at `endMinute`. A window whose start equals its end is refused by validation.
public struct VaultTimeWindow: Sendable, Codable, Equatable {
    public static let minutesPerDay = 1440

    public var weekdays: [Int]
    public var startMinute: Int
    public var endMinute: Int
    public var timeZone: String

    public init(weekdays: [Int], startMinute: Int, endMinute: Int, timeZone: String) {
        self.weekdays = weekdays
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.timeZone = timeZone
    }

    public var wrapsMidnight: Bool { endMinute < startMinute }
}

/// Rate, time and concurrency limits. Defaults: 6 fills an hour, 30 a day, no window, no hard
/// expiry, one fill at a time.
public struct VaultLimits: Sendable, Equatable {
    public static let defaultPerHour = 6
    public static let defaultPerDay = 30
    public static let defaultConcurrent = 1

    public var perHour: Int
    public var perDay: Int
    /// `nil` allows any time. When present, a fill must fall inside at least one window.
    public var window: [VaultTimeWindow]?
    /// A hard expiry no lease renewal extends. At or after it nothing fills, and no per-use
    /// approval is offered.
    public var notAfter: Date?
    public var concurrent: Int

    public init(
        perHour: Int = VaultLimits.defaultPerHour,
        perDay: Int = VaultLimits.defaultPerDay,
        window: [VaultTimeWindow]? = nil,
        notAfter: Date? = nil,
        concurrent: Int = VaultLimits.defaultConcurrent
    ) {
        self.perHour = perHour
        self.perDay = perDay
        self.window = window
        self.notAfter = notAfter
        self.concurrent = concurrent
    }
}

extension VaultLimits: Codable {
    private enum CodingKeys: String, CodingKey {
        case perHour, perDay, window, notAfter, concurrent
    }

    /// A missing count reads as its default.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            perHour: try container.decodeIfPresent(Int.self, forKey: .perHour)
                ?? Self.defaultPerHour,
            perDay: try container.decodeIfPresent(Int.self, forKey: .perDay) ?? Self.defaultPerDay,
            window: try container.decodeIfPresent([VaultTimeWindow].self, forKey: .window),
            notAfter: try container.decodeIfPresent(Date.self, forKey: .notAfter),
            concurrent: try container.decodeIfPresent(Int.self, forKey: .concurrent)
                ?? Self.defaultConcurrent)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(perHour, forKey: .perHour)
        try container.encode(perDay, forKey: .perDay)
        try container.encodeIfPresent(window, forKey: .window)
        try container.encodeIfPresent(notAfter, forKey: .notAfter)
        try container.encode(concurrent, forKey: .concurrent)
    }
}

// MARK: - Lease, authorship, history

/// The standing-grant lease: standing fills stop at `expiresAt` until a member device other than
/// the broker renews it (plan §3.2, §10 Q2).
public struct VaultGrantLease: Sendable, Codable, Equatable {
    public var expiresAt: Date
    /// The device that last renewed the lease.
    public var renewedBy: String

    public init(expiresAt: Date, renewedBy: String) {
        self.expiresAt = expiresAt
        self.renewedBy = renewedBy
    }
}

/// The authoring device and its signature over ``VaultEntryCodec/signingPayload(_:)``.
/// Defined for V2; nothing in V1 signs or verifies.
public struct VaultAuthorship: Sendable, Codable, Equatable {
    public var deviceID: String
    public var signature: Data

    public init(deviceID: String, signature: Data) {
        self.deviceID = deviceID
        self.signature = signature
    }
}

/// A previous secret value, kept so a lost concurrent edit is recoverable (plan §3.2: the last
/// two values, for 30 days).
public struct VaultHistoryItem: Sendable, Codable, Equatable {
    /// The most history items an entry holds.
    public static let maxCount = 2

    public var secret: VaultSecret
    public var lineage: Date
    public var replacedAt: Date

    public init(secret: VaultSecret, lineage: Date, replacedAt: Date) {
        self.secret = secret
        self.lineage = lineage
        self.replacedAt = replacedAt
    }
}

extension VaultHistoryItem: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String { "VaultHistoryItem(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

// MARK: - Entry

/// One credential. Stored whole as one secret item (``VaultStorage``), encoded canonically by
/// ``VaultEntryCodec``.
///
/// Top-level JSON keys this build does not know are kept and written back unchanged, so a record
/// written (and, from V2, signed) by a later version survives a read-modify-write here.
public struct VaultEntry: Sendable, Equatable {
    public var id: UUID
    /// +1 on every change.
    public var version: UInt64
    public var clock: VaultEntryClock
    /// When the secret was last deliberately set.
    public var lineage: Date
    public var label: String
    public var kind: VaultEntryKind
    public var username: String?
    public var revealUsername: Bool
    public var secret: VaultSecret
    public var totp: VaultTOTP?
    /// Kept in the order given.
    public var bindings: [VaultBinding]
    /// Written sorted.
    public var ssoOrigins: [String]
    /// Written sorted by device ID.
    public var delivery: [VaultDelivery]
    public var grant: VaultGrant
    public var limits: VaultLimits
    public var grantLease: VaultGrantLease?
    public var authoredBy: VaultAuthorship?
    public var history: [VaultHistoryItem]

    /// Top-level fields this build does not know, preserved verbatim through decode and encode.
    var unknownFields: [String: VaultJSONValue]

    public init(
        id: UUID,
        version: UInt64 = 1,
        clock: VaultEntryClock,
        lineage: Date,
        label: String,
        kind: VaultEntryKind,
        username: String? = nil,
        revealUsername: Bool = false,
        secret: VaultSecret,
        totp: VaultTOTP? = nil,
        bindings: [VaultBinding] = [],
        ssoOrigins: [String] = [],
        delivery: [VaultDelivery] = [],
        grant: VaultGrant = VaultGrant(),
        limits: VaultLimits = VaultLimits(),
        grantLease: VaultGrantLease? = nil,
        authoredBy: VaultAuthorship? = nil,
        history: [VaultHistoryItem] = []
    ) {
        self.id = id
        self.version = version
        self.clock = clock
        self.lineage = lineage
        self.label = label
        self.kind = kind
        self.username = username
        self.revealUsername = revealUsername
        self.secret = secret
        self.totp = totp
        self.bindings = bindings
        self.ssoOrigins = ssoOrigins
        self.delivery = delivery
        self.grant = grant
        self.limits = limits
        self.grantLease = grantLease
        self.authoredBy = authoredBy
        self.history = history
        self.unknownFields = [:]
    }

    /// Whether the record carried top-level fields this build does not know.
    public var hasUnknownFields: Bool { !unknownFields.isEmpty }

    /// The names of those fields, sorted. Names only; the values are never exposed.
    public var unknownFieldNames: [String] { unknownFields.keys.sorted() }
}

extension VaultEntry: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "VaultEntry(id: \(id.uuidString.lowercased()), version: \(version))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["id": id.uuidString.lowercased(), "version": version],
            displayStyle: .struct)
    }
}

// MARK: - Entry wire form

/// The top-level JSON keys of a `VaultEntry`.
enum VaultEntryField: String, CaseIterable {
    case id, version, clock, lineage, label, kind, username, revealUsername, secret, totp
    case bindings, ssoOrigins, delivery, grant, limits, grantLease, authoredBy, history

    static let names: Set<String> = Set(allCases.map(\.rawValue))
}

extension VaultEntry: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: VaultAnyKey.self)
        func key(_ field: VaultEntryField) -> VaultAnyKey { VaultAnyKey(field.rawValue) }

        let idText = try container.decode(String.self, forKey: key(.id))
        guard let id = VaultStorage.parseLowercaseUUID(idText) else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: container.codingPath + [key(.id)],
                    debugDescription: "field id must be a lowercase UUID"))
        }
        self.init(
            id: id,
            version: try container.decode(UInt64.self, forKey: key(.version)),
            clock: try container.decode(VaultEntryClock.self, forKey: key(.clock)),
            lineage: try container.decode(Date.self, forKey: key(.lineage)),
            label: try container.decode(String.self, forKey: key(.label)),
            kind: try container.decode(VaultEntryKind.self, forKey: key(.kind)),
            username: try container.decodeIfPresent(String.self, forKey: key(.username)),
            revealUsername: try container.decodeIfPresent(Bool.self, forKey: key(.revealUsername))
                ?? false,
            secret: try container.decode(VaultSecret.self, forKey: key(.secret)),
            totp: try container.decodeIfPresent(VaultTOTP.self, forKey: key(.totp)),
            bindings: try container.decodeIfPresent([VaultBinding].self, forKey: key(.bindings))
                ?? [],
            ssoOrigins: try container.decodeIfPresent([String].self, forKey: key(.ssoOrigins))
                ?? [],
            delivery: try container.decodeIfPresent([VaultDelivery].self, forKey: key(.delivery))
                ?? [],
            grant: try container.decode(VaultGrant.self, forKey: key(.grant)),
            limits: try container.decodeIfPresent(VaultLimits.self, forKey: key(.limits))
                ?? VaultLimits(),
            grantLease: try container.decodeIfPresent(
                VaultGrantLease.self, forKey: key(.grantLease)),
            authoredBy: try container.decodeIfPresent(
                VaultAuthorship.self, forKey: key(.authoredBy)),
            history: try container.decodeIfPresent([VaultHistoryItem].self, forKey: key(.history))
                ?? [])

        var unknown: [String: VaultJSONValue] = [:]
        for anyKey in container.allKeys where !VaultEntryField.names.contains(anyKey.stringValue) {
            unknown[anyKey.stringValue] = try container.decode(VaultJSONValue.self, forKey: anyKey)
        }
        self.unknownFields = unknown
    }

    public func encode(to encoder: Encoder) throws {
        try encode(to: encoder, includingAuthorship: true)
    }

    /// The canonical field set. `delivery` is written sorted by device ID (then `autoAccept`, so a
    /// duplicate still sorts deterministically), `ssoOrigins` sorted, `bindings` in the order
    /// given, nil optionals left out, and every preserved unknown field written back.
    func encode(to encoder: Encoder, includingAuthorship: Bool) throws {
        var container = encoder.container(keyedBy: VaultAnyKey.self)
        func key(_ field: VaultEntryField) -> VaultAnyKey { VaultAnyKey(field.rawValue) }

        try container.encode(id.uuidString.lowercased(), forKey: key(.id))
        try container.encode(version, forKey: key(.version))
        try container.encode(clock, forKey: key(.clock))
        try container.encode(lineage, forKey: key(.lineage))
        try container.encode(label, forKey: key(.label))
        try container.encode(kind, forKey: key(.kind))
        try container.encodeIfPresent(username, forKey: key(.username))
        try container.encode(revealUsername, forKey: key(.revealUsername))
        try container.encode(secret, forKey: key(.secret))
        try container.encodeIfPresent(totp, forKey: key(.totp))
        try container.encode(bindings, forKey: key(.bindings))
        try container.encode(ssoOrigins.sorted(), forKey: key(.ssoOrigins))
        try container.encode(
            delivery.sorted {
                ($0.deviceID, $0.autoAccept ? 1 : 0) < ($1.deviceID, $1.autoAccept ? 1 : 0)
            },
            forKey: key(.delivery))
        try container.encode(grant, forKey: key(.grant))
        try container.encode(limits, forKey: key(.limits))
        try container.encodeIfPresent(grantLease, forKey: key(.grantLease))
        if includingAuthorship {
            try container.encodeIfPresent(authoredBy, forKey: key(.authoredBy))
        }
        try container.encode(history, forKey: key(.history))
        for (name, value) in unknownFields where !VaultEntryField.names.contains(name) {
            try container.encode(value, forKey: VaultAnyKey(name))
        }
    }
}

// MARK: - Shared coding helpers

/// A coding key for any string, used where the key set is open (the entry's unknown fields, the
/// one-key secret object).
struct VaultAnyKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int? { nil }

    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// A decoding error that names the field and never the value.
func vaultUnsupportedValue(_ codingPath: [any CodingKey], _ field: String) -> DecodingError {
    DecodingError.dataCorrupted(
        .init(codingPath: codingPath, debugDescription: "unsupported value for field \(field)"))
}

/// A JSON value kept verbatim for an unknown top-level field.
///
/// Not `JSONValue`: that type holds every number as a `Double`, which would change an integer
/// above 2^53 on the way back out and so break a later version's signature over the record.
/// Integers here stay integers. Strings are tried before numbers, so the strings ProtocolJSON
/// uses for non-finite floats (`"NaN"`, `"Infinity"`) stay strings.
indirect enum VaultJSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case string(String)
    case integer(Int64)
    case unsigned(UInt64)
    case double(Double)
    case array([VaultJSONValue])
    case object([String: VaultJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .unsigned(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode([VaultJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: VaultJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "unsupported JSON value in an unknown field")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .unsigned(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
