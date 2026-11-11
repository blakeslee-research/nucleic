import Foundation
import HydrangeaProtocol

// The canonical form of a vault entry: `ProtocolJSON` (sorted keys, dates as reference-date
// doubles, data as base64, unescaped slashes), with the array rules of `VaultEntry.encode(to:)`.
// Pinned by hydrangea/fixtures/vault-entry/v1.
//
// Every error this file produces names fields, lengths and positions only. None carries a value,
// a key's contents or an underlying decoder message, because a record is mostly secret.

// MARK: - Errors

/// Why an entry could not be decoded. Carries a reason and a path built from schema field names and
/// array positions; a key this build does not know shows as `?`.
public struct VaultEntryDecodingError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Reason: String, Sendable {
        /// Not a JSON document.
        case notJSON
        /// A required field is missing.
        case missingField
        /// A field has the wrong JSON type, or is null where a value is required.
        case wrongType
        /// A field has a value this build does not accept.
        case invalidValue
        /// The record's id is not the id its storage account names.
        case idMismatch
        /// Anything else the decoder reported.
        case unreadable
    }

    public var reason: Reason
    /// For example `grant.mode` or `history[1].secret`. Empty for the record itself.
    public var path: String

    public init(reason: Reason, path: String = "") {
        self.reason = reason
        self.path = path
    }

    public var description: String {
        path.isEmpty ? "vault entry: \(reason.rawValue)" : "vault entry: \(reason.rawValue) at \(path)"
    }
}

/// An entry could not be encoded. Carries nothing: the encoder's own error would include the value.
public struct VaultEntryEncodingError: Error, Sendable, Equatable, CustomStringConvertible {
    public init() {}
    public var description: String { "vault entry: encoding failed" }
}

/// Why an entry is refused by ``VaultEntryCodec/validate(_:)``. Names a field path, a reason and,
/// where it helps, a length in bytes or a count; for a web binding, the binding's own error.
public struct VaultEntryValidationError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Reason: String, Sendable {
        case empty
        case tooLong
        case tooMany
        case negative
        case outOfRange
        case invalidCharacter
        case duplicate
        case unsupportedValue
        case invalidTimeZone
        case emptyWindow
        /// A web binding failed its own validation; see `binding`.
        case invalidBinding
        /// The kind needs a field or binding the entry lacks.
        case requiredForKind
    }

    /// A schema path such as `secret.value`, `limits.window[0].startMinute` or `bindings[2]`.
    public var field: String
    public var reason: Reason
    public var length: Int?
    public var binding: VaultBindingValidationError?

    public init(
        field: String, reason: Reason, length: Int? = nil,
        binding: VaultBindingValidationError? = nil
    ) {
        self.field = field
        self.reason = reason
        self.length = length
        self.binding = binding
    }

    public var description: String {
        var text = "\(field): \(reason.rawValue)"
        if let length { text += " (length \(length))" }
        if let binding { text += " [\(binding.description)]" }
        return text
    }
}

// MARK: - Metadata

/// The non-secret fields of an entry, decoded without ever building its secret, TOTP or history
/// values. Labels and usernames are still sensitive, so this type is redacted like the entry.
public struct VaultEntryMetadata: Sendable, Equatable {
    public var id: UUID
    public var version: UInt64
    public var clock: VaultEntryClock
    public var lineage: Date
    public var label: String
    public var kind: VaultEntryKind
    public var username: String?
    public var revealUsername: Bool
    /// Whether the record carries a non-null `totp`. The seed itself is not decoded.
    public var hasTOTP: Bool
    public var bindings: [VaultBinding]
    public var ssoOrigins: [String]
    public var delivery: [VaultDelivery]
    public var grant: VaultGrant
    public var limits: VaultLimits
    public var grantLease: VaultGrantLease?
    public var authoredBy: VaultAuthorship?
}

extension VaultEntryMetadata: Decodable {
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
        // The secret must be there, but it is not decoded.
        guard container.contains(key(.secret)) else {
            throw DecodingError.keyNotFound(
                key(.secret),
                .init(codingPath: container.codingPath, debugDescription: "missing field secret"))
        }
        // `decodeNil` reports whether the value is null without decoding a non-null one.
        var hasTOTP = false
        if container.contains(key(.totp)) {
            let isNull = try container.decodeNil(forKey: key(.totp))
            hasTOTP = !isNull
        }

        self.id = id
        self.version = try container.decode(UInt64.self, forKey: key(.version))
        self.clock = try container.decode(VaultEntryClock.self, forKey: key(.clock))
        self.lineage = try container.decode(Date.self, forKey: key(.lineage))
        self.label = try container.decode(String.self, forKey: key(.label))
        self.kind = try container.decode(VaultEntryKind.self, forKey: key(.kind))
        self.username = try container.decodeIfPresent(String.self, forKey: key(.username))
        self.revealUsername =
            try container.decodeIfPresent(Bool.self, forKey: key(.revealUsername)) ?? false
        self.hasTOTP = hasTOTP
        self.bindings = try container.decodeIfPresent([VaultBinding].self, forKey: key(.bindings)) ?? []
        self.ssoOrigins = try container.decodeIfPresent([String].self, forKey: key(.ssoOrigins)) ?? []
        self.delivery = try container.decodeIfPresent([VaultDelivery].self, forKey: key(.delivery)) ?? []
        self.grant = try container.decode(VaultGrant.self, forKey: key(.grant))
        self.limits = try container.decodeIfPresent(VaultLimits.self, forKey: key(.limits)) ?? VaultLimits()
        self.grantLease = try container.decodeIfPresent(VaultGrantLease.self, forKey: key(.grantLease))
        self.authoredBy = try container.decodeIfPresent(VaultAuthorship.self, forKey: key(.authoredBy))
    }
}

extension VaultEntryMetadata: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String {
        "VaultEntryMetadata(id: \(id.uuidString.lowercased()), version: \(version))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["id": id.uuidString.lowercased(), "version": version],
            displayStyle: .struct)
    }
}

// MARK: - Codec

public enum VaultEntryCodec {
    // MARK: Encode

    /// The canonical bytes of `entry`: what is stored, and (minus `authoredBy`) what V2 signs.
    public static func encodeCanonical(_ entry: VaultEntry) throws(VaultEntryEncodingError) -> Data {
        do {
            return try ProtocolJSON.makeEncoder().encode(entry)
        } catch {
            throw VaultEntryEncodingError()
        }
    }

    /// The canonical record without `authoredBy`: the bytes an authoring device signs (V2).
    /// Nothing in V1 signs or verifies. Unknown top-level fields are included, so a field a later
    /// version adds is covered by that version's signature and survives this build.
    public static func signingPayload(_ entry: VaultEntry) throws(VaultEntryEncodingError) -> Data {
        do {
            return try ProtocolJSON.makeEncoder().encode(SigningView(entry: entry))
        } catch {
            throw VaultEntryEncodingError()
        }
    }

    private struct SigningView: Encodable {
        let entry: VaultEntry
        func encode(to encoder: Encoder) throws {
            try entry.encode(to: encoder, includingAuthorship: false)
        }
    }

    // MARK: Decode

    /// Decodes a stored record. Lenient where the canonical form is a default (a missing array is
    /// empty, missing limits are the defaults), strict on the id (lowercase UUID), the secret (one
    /// key out of `password`, `token`, `value`) and every closed enum.
    public static func decode(_ data: Data) throws(VaultEntryDecodingError) -> VaultEntry {
        do {
            return try ProtocolJSON.makeDecoder().decode(VaultEntry.self, from: data)
        } catch {
            throw sanitize(error)
        }
    }

    /// ``decode(_:)``, then overwrites `data` with zeros.
    ///
    /// Best effort only: the bytes are zeroed in place when this is the only reference to the
    /// buffer, and otherwise only this copy is. The decoder's internal copies and the decoded
    /// `String`s cannot be wiped from Swift. The point is to shorten how long the plaintext
    /// record sits in a buffer this module owns.
    public static func decode(wiping data: inout Data) throws(VaultEntryDecodingError) -> VaultEntry {
        defer { wipe(&data) }
        return try decode(data)
    }

    /// The non-secret fields only. The secret, TOTP and history values are skipped by the decoder
    /// and never become Swift values (the record is still parsed, so their bytes are in `data`).
    public static func decodeMetadata(_ data: Data) throws(VaultEntryDecodingError) -> VaultEntryMetadata {
        do {
            return try ProtocolJSON.makeDecoder().decode(VaultEntryMetadata.self, from: data)
        } catch {
            throw sanitize(error)
        }
    }

    /// ``decodeMetadata(_:)``, then overwrites `data` with zeros (best effort, as for
    /// ``decode(wiping:)``).
    public static func decodeMetadata(wiping data: inout Data) throws(VaultEntryDecodingError) -> VaultEntryMetadata {
        defer { wipe(&data) }
        return try decodeMetadata(data)
    }

    /// Zeroes `data` in place when its buffer is uniquely referenced. Best effort.
    static func wipe(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.resetBytes(in: data.startIndex..<data.endIndex)
    }

    // MARK: Error sanitizing

    /// Every field name in the entry schema, nested ones included. A coding-path key outside this
    /// set prints as `?`.
    static let schemaFieldNames: Set<String> = VaultEntryField.names.union([
        // clock
        "ms", "counter", "deviceID",
        // secret
        "password", "token", "value",
        // totp
        "seedBase32", "algorithm", "digits", "period",
        // bindings
        "type", "platform", "scheme", "host", "port", "match", "path", "allowInsecure",
        "bundleID", "teamID", "executable", "atspiName",
        // delivery
        "autoAccept",
        // grant
        "mode", "devices", "executors", "minTier", "products",
        // limits and windows
        "perHour", "perDay", "window", "notAfter", "concurrent",
        "weekdays", "startMinute", "endMinute", "timeZone",
        // lease, authorship, history
        "expiresAt", "renewedBy", "signature", "replacedAt",
    ])

    /// Maps any decoder error to a reason and a schema path. Never keeps the decoder's message or
    /// its underlying error.
    static func sanitize(_ error: any Error) -> VaultEntryDecodingError {
        if let error = error as? VaultEntryDecodingError { return error }
        guard let decodingError = error as? DecodingError else {
            return VaultEntryDecodingError(reason: .unreadable)
        }
        switch decodingError {
        case .keyNotFound(let key, let context):
            return VaultEntryDecodingError(
                reason: .missingField, path: render(context.codingPath + [key]))
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return VaultEntryDecodingError(reason: .wrongType, path: render(context.codingPath))
        case .dataCorrupted(let context):
            if context.codingPath.isEmpty {
                return VaultEntryDecodingError(reason: .notJSON)
            }
            return VaultEntryDecodingError(reason: .invalidValue, path: render(context.codingPath))
        @unknown default:
            return VaultEntryDecodingError(reason: .unreadable)
        }
    }

    private static func render(_ path: [any CodingKey]) -> String {
        var text = ""
        for key in path {
            if let index = key.intValue {
                text += "[\(index)]"
            } else {
                let name = schemaFieldNames.contains(key.stringValue) ? key.stringValue : "?"
                text += text.isEmpty ? name : ".\(name)"
            }
        }
        return text
    }

    // MARK: Validate

    /// The longest label accepted, in UTF-8 bytes.
    public static let maxLabelBytes = 256
    /// The longest username accepted, in UTF-8 bytes.
    public static let maxUsernameBytes = 512
    /// The longest TOTP seed accepted, in UTF-8 bytes.
    public static let maxSeedBytes = 256
    /// The longest `ssoOrigins` entry accepted, in UTF-8 bytes.
    public static let maxOriginBytes = 512
    /// The longest device ID, executor, product or app identifier accepted, in UTF-8 bytes.
    public static let maxIdentifierBytes = 255
    /// The longest Linux executable path accepted, in UTF-8 bytes.
    public static let maxExecutablePathBytes = 4096

    /// Checks what the type system cannot: sizes, the binding rules (each web binding through
    /// `VaultWebBinding.validate()`: https unless `allowInsecure`, the host form, …), non-negative
    /// limits, well-formed windows and the per-kind presence rules:
    ///
    /// - `webLogin` needs at least one web binding;
    /// - `appLogin` needs at least one app binding;
    /// - `totpSeed` needs `totp`;
    /// - `apiToken`, `secret` and kinds this build does not know have no extra rule.
    public static func validate(_ entry: VaultEntry) throws(VaultEntryValidationError) {
        try checkText(entry.label, field: "label", max: maxLabelBytes)
        if let username = entry.username {
            try checkText(username, field: "username", max: maxUsernameBytes)
        }
        try checkSecret(entry.secret, field: "secret.value")
        if let totp = entry.totp { try checkTOTP(totp) }

        guard entry.clock.ms >= 0 else { throw .init(field: "clock.ms", reason: .negative) }
        guard (0...SharedStateClock.maxCounter).contains(entry.clock.counter) else {
            throw .init(field: "clock.counter", reason: .outOfRange)
        }
        try checkText(entry.clock.deviceID, field: "clock.deviceID", max: maxIdentifierBytes)

        for (index, binding) in entry.bindings.enumerated() {
            try checkBinding(binding, field: "bindings[\(index)]")
        }

        var origins = Set<String>()
        for (index, origin) in entry.ssoOrigins.enumerated() {
            try checkText(origin, field: "ssoOrigins[\(index)]", max: maxOriginBytes)
            guard origin.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else {
                throw .init(
                    field: "ssoOrigins[\(index)]", reason: .invalidCharacter,
                    length: origin.utf8.count)
            }
            guard origins.insert(origin).inserted else {
                throw .init(field: "ssoOrigins[\(index)]", reason: .duplicate)
            }
        }

        var deliveryDevices = Set<String>()
        for (index, delivery) in entry.delivery.enumerated() {
            try checkText(
                delivery.deviceID, field: "delivery[\(index)].deviceID", max: maxIdentifierBytes)
            guard deliveryDevices.insert(delivery.deviceID).inserted else {
                throw .init(field: "delivery[\(index)].deviceID", reason: .duplicate)
            }
        }

        try checkGrant(entry.grant)
        try checkLimits(entry.limits)

        if let lease = entry.grantLease {
            try checkText(lease.renewedBy, field: "grantLease.renewedBy", max: maxIdentifierBytes)
        }
        if let authoredBy = entry.authoredBy {
            try checkText(authoredBy.deviceID, field: "authoredBy.deviceID", max: maxIdentifierBytes)
        }

        guard entry.history.count <= VaultHistoryItem.maxCount else {
            throw .init(field: "history", reason: .tooMany, length: entry.history.count)
        }
        for (index, item) in entry.history.enumerated() {
            try checkSecret(item.secret, field: "history[\(index)].secret.value")
        }

        try checkKind(entry)
    }

    private static func checkText(
        _ text: String, field: String, max: Int
    ) throws(VaultEntryValidationError) {
        let length = text.utf8.count
        guard length > 0 else { throw .init(field: field, reason: .empty) }
        guard length <= max else { throw .init(field: field, reason: .tooLong, length: length) }
    }

    private static func checkSecret(
        _ secret: VaultSecret, field: String
    ) throws(VaultEntryValidationError) {
        let length = secret.value.utf8.count
        guard length <= VaultSecret.maxValueBytes else {
            throw .init(field: field, reason: .tooLong, length: length)
        }
    }

    private static func checkTOTP(_ totp: VaultTOTP) throws(VaultEntryValidationError) {
        try checkText(totp.seedBase32, field: "totp.seedBase32", max: maxSeedBytes)
        var sawPadding = false
        for byte in totp.seedBase32.utf8 {
            if byte == UInt8(ascii: "=") {
                sawPadding = true
                continue
            }
            let isUpper = byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")
            let isLower = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")
            let isDigit = byte >= UInt8(ascii: "2") && byte <= UInt8(ascii: "7")
            guard !sawPadding, isUpper || isLower || isDigit else {
                throw .init(
                    field: "totp.seedBase32", reason: .invalidCharacter,
                    length: totp.seedBase32.utf8.count)
            }
        }
        guard totp.digits == 6 || totp.digits == 8 else {
            throw .init(field: "totp.digits", reason: .unsupportedValue)
        }
        guard (1...300).contains(totp.period) else {
            throw .init(field: "totp.period", reason: .outOfRange)
        }
    }

    private static func checkBinding(
        _ binding: VaultBinding, field: String
    ) throws(VaultEntryValidationError) {
        switch binding {
        case .web(let web):
            do throws(VaultBindingValidationError) {
                try web.validate()
            } catch {
                throw .init(field: field, reason: .invalidBinding, binding: error)
            }
        case .appMacOS(let bundleID, let teamID):
            try checkText(bundleID, field: "\(field).bundleID", max: maxIdentifierBytes)
            if let teamID {
                try checkText(teamID, field: "\(field).teamID", max: maxIdentifierBytes)
            }
        case .appLinux(let executable, let atspiName):
            try checkText(executable, field: "\(field).executable", max: maxExecutablePathBytes)
            guard executable.utf8.first == UInt8(ascii: "/") else {
                throw .init(
                    field: "\(field).executable", reason: .unsupportedValue,
                    length: executable.utf8.count)
            }
            if let atspiName {
                try checkText(atspiName, field: "\(field).atspiName", max: maxIdentifierBytes)
            }
        }
    }

    private static func checkGrant(_ grant: VaultGrant) throws(VaultEntryValidationError) {
        for (index, device) in grant.devices.enumerated() {
            try checkText(device, field: "grant.devices[\(index)]", max: maxIdentifierBytes)
        }
        for (index, executor) in grant.executors.enumerated() {
            try checkText(executor, field: "grant.executors[\(index)]", max: maxIdentifierBytes)
        }
        for (index, product) in (grant.products ?? []).enumerated() {
            try checkText(product, field: "grant.products[\(index)]", max: maxIdentifierBytes)
        }
    }

    private static func checkLimits(_ limits: VaultLimits) throws(VaultEntryValidationError) {
        guard limits.perHour >= 0 else { throw .init(field: "limits.perHour", reason: .negative) }
        guard limits.perDay >= 0 else { throw .init(field: "limits.perDay", reason: .negative) }
        guard limits.concurrent >= 0 else {
            throw .init(field: "limits.concurrent", reason: .negative)
        }
        guard let windows = limits.window else { return }
        // An empty list would mean "never"; leave `window` out instead.
        guard !windows.isEmpty else { throw .init(field: "limits.window", reason: .empty) }
        for (index, window) in windows.enumerated() {
            let field = "limits.window[\(index)]"
            guard !window.weekdays.isEmpty else {
                throw .init(field: "\(field).weekdays", reason: .empty)
            }
            guard window.weekdays.allSatisfy({ (1...7).contains($0) }) else {
                throw .init(field: "\(field).weekdays", reason: .outOfRange)
            }
            guard Set(window.weekdays).count == window.weekdays.count else {
                throw .init(field: "\(field).weekdays", reason: .duplicate)
            }
            guard (0..<VaultTimeWindow.minutesPerDay).contains(window.startMinute) else {
                throw .init(field: "\(field).startMinute", reason: .outOfRange)
            }
            guard (0...VaultTimeWindow.minutesPerDay).contains(window.endMinute) else {
                throw .init(field: "\(field).endMinute", reason: .outOfRange)
            }
            guard window.startMinute != window.endMinute else {
                throw .init(field: field, reason: .emptyWindow)
            }
            guard TimeZone(identifier: window.timeZone) != nil else {
                throw .init(
                    field: "\(field).timeZone", reason: .invalidTimeZone,
                    length: window.timeZone.utf8.count)
            }
        }
    }

    private static func checkKind(_ entry: VaultEntry) throws(VaultEntryValidationError) {
        var hasWeb = false
        var hasApp = false
        for binding in entry.bindings {
            switch binding {
            case .web: hasWeb = true
            case .appMacOS, .appLinux: hasApp = true
            }
        }
        if entry.kind == .webLogin, !hasWeb {
            throw .init(field: "bindings", reason: .requiredForKind)
        }
        if entry.kind == .appLogin, !hasApp {
            throw .init(field: "bindings", reason: .requiredForKind)
        }
        if entry.kind == .totpSeed, entry.totp == nil {
            throw .init(field: "totp", reason: .requiredForKind)
        }
    }
}
