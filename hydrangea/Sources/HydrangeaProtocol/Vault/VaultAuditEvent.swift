import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// What a vault audit event records (credential vault plan §6.1.3, "Audit event per outcome"). An
/// open raw string, like `FeedEvent.Kind`: an unknown kind decodes and round-trips unchanged, so a
/// later wave adds kinds without a format change.
public struct VaultAuditKind: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A neutral change applied.
    public static let accepted = VaultAuditKind(rawValue: "accepted")
    /// A rotation applied (secret, username, TOTP or lineage changed).
    public static let rotated = VaultAuditKind(rawValue: "rotated")
    /// A narrowing applied.
    public static let narrowed = VaultAuditKind(rawValue: "narrowed")
    /// A new entry or a widening held until confirmed on this device.
    public static let held = VaultAuditKind(rawValue: "held")
    /// A held record deleted because an applied version caught up with it.
    public static let heldSuperseded = VaultAuditKind(rawValue: "heldSuperseded")
    /// A held record confirmed on this device.
    public static let confirmed = VaultAuditKind(rawValue: "confirmed")
    /// A held record dismissed on this device.
    public static let dismissed = VaultAuditKind(rawValue: "dismissed")
    /// An arrival refused; `reason` says why.
    public static let refused = VaultAuditKind(rawValue: "refused")
    /// This device was withdrawn from an entry's delivery.
    public static let withdrawn = VaultAuditKind(rawValue: "withdrawn")
    /// A record kept as a conflict item.
    public static let conflict = VaultAuditKind(rawValue: "conflict")
    /// An entry deleted, locally or by a tombstone.
    public static let deleted = VaultAuditKind(rawValue: "deleted")
    /// A tombstone refused; `reason` says why.
    public static let deletionRefused = VaultAuditKind(rawValue: "deletionRefused")
    /// The first event of a new chain: the writer had no readable saved head.
    public static let chainStarted = VaultAuditKind(rawValue: "chainStarted")
    // (V2-D8) No `autoAccepted`: V2 never auto-applies.

    // V3 (credential vault plan §6.2.6): the fill broker's events. Values of this open raw string, so no format change.
    // Each rides the existing top-level `requesterDeviceID`, `executorHostDeviceID` and `sessionID`, and carries the
    // executor, the salted site digest, the fields filled and a breaker key only as tagged values inside `fields`
    // (`VaultFillAuditFields`), never as a new field of the event: a V2 build recomputes the signature over the fields
    // it knows, so a new top-level field would make it reject the event and hold every later one as a gap.
    /// A fill passed the broker's checks up to the executor and an attestation was asked for.
    public static let fillRequested = VaultAuditKind(rawValue: "fillRequested")
    /// A verified receipt said the fields were filled.
    public static let filled = VaultAuditKind(rawValue: "filled")
    /// A fill was refused; `reason` is the refusal code.
    public static let fillRefused = VaultAuditKind(rawValue: "fillRefused")
    /// A per-use fill asked for an approval.
    public static let fillApprovalRequested = VaultAuditKind(rawValue: "fillApprovalRequested")
    /// A per-use fill was approved.
    public static let fillApproved = VaultAuditKind(rawValue: "fillApproved")
    /// A per-use fill was denied; `reason` is `timedOut` for a timeout.
    public static let fillDenied = VaultAuditKind(rawValue: "fillDenied")
    /// The workspace was handed to the operator instead of filling.
    public static let fillHandedToOperator = VaultAuditKind(rawValue: "fillHandedToOperator")
    /// The misfill breaker suspended a session, an entry or a device; `reason` is the count.
    public static let breakerTripped = VaultAuditKind(rawValue: "breakerTripped")
    /// A suspended session, entry or device was resumed.
    public static let breakerResumed = VaultAuditKind(rawValue: "breakerResumed")
    /// An executor was admitted on this broker.
    public static let executorAdmitted = VaultAuditKind(rawValue: "executorAdmitted")
    /// An executor was revoked on this broker.
    public static let executorRevoked = VaultAuditKind(rawValue: "executorRevoked")

    /// `rawValue.hasPrefix("fill")`, so V3's fill events (`fillRequested`, `filled`, `fillRefused`,
    /// ...) need no V2 change.
    public var isFillEvent: Bool { rawValue.hasPrefix("fill") }
}

/// One event of a device's vault audit chain: the payload of the `vault.audit` cast channel
/// (`typeID` `hydrangea.vault.audit.v1`). Each device that holds vault entries writes its own chain
/// (`VaultAuditWriter` in `HydrangeaVault`); `AuditChainVerifier` checks one.
///
/// **Never a secret.** The event carries IDs, a version, reason codes, policy field names and, for
/// an entry's label, only `labelDigest` (SHA-256 of the label salted with the entry ID,
/// `labelDigest(of:entryID:)`). Nothing derived from a
/// secret, username, TOTP seed or origin is ever written into it.
///
/// **Canonical bytes.** `CBOREncoder(wireDialect: .v1)` of a map of every field but `signature`,
/// with nil fields left out and `fields` sorted by UTF-8 bytes with duplicates removed (an empty list
/// is left out like nil). The encoder orders map keys bytewise by their encoded form (RFC 8949
/// §4.2.1). `Data` fields ride in `Data`'s `Codable` form, an array of integers. Integers use their
/// shortest form; no floats, no tags. The corpus `hydrangea/fixtures/vault-audit/v1` pins them.
///
/// **Hash and signature.** `eventHash()` is SHA-256 of the canonical bytes; the next event's
/// `prevHash` is that hash. The signature is Ed25519 over `signingDomain` followed by the canonical
/// bytes, by the writing device's signing key; it is not part of the hashed or signed bytes.
///
/// **Caps** (checked by `canonicalBytes()`, and therefore by signing, hashing and verifying, and
/// on decode): `origin` and `kind` 1 to 128 UTF-8 bytes; every other string 1 to 128 bytes when
/// present; `reason` 1 to 64; `fields` at most 16 entries (counted before de-duplication), each 1
/// to 128 bytes; `chainID` 16 bytes; `prevHash` 32; `labelDigest` 32 when present; `entryID` a
/// lowercase canonical UUID when present; `seq` at least 1; `signature` at most 64 bytes on decode,
/// exactly 64 to verify; the canonical bytes at most `maximumCanonicalBytes`.
public struct VaultAuditEvent: CastPayload, AuditChainEvent, Sendable, Equatable {
    public static let typeID = "hydrangea.vault.audit.v1"
    public static let signingDomain = Data("hydrangea-vault-audit-v1".utf8) + Data([0])
    public static let maximumCanonicalBytes = 3072

    public var origin: String                    // the writing device's ID
    public var chainID: Data                     // 16 random bytes, new whenever the chain restarts
    public var seq: UInt64                       // 1 for the first event, +1 per event
    public var prevHash: Data                    // 32 bytes: eventHash() of seq - 1; 32 zero bytes at seq 1
    public var atMilliseconds: UInt64
    public var kind: VaultAuditKind
    public var entryID: String?                  // lowercase UUID
    public var entryVersion: UInt64?
    public var labelDigest: Data?                // labelDigest(of:entryID:), 32 bytes
    public var peerDeviceID: String?             // the sender, or the counterpart of a local action
    public var authorDeviceID: String?
    public var reason: String?                   // a VaultArrivalRefusal or VaultIgnoreReason raw value, at most 64 bytes
    public var fields: [String]?                 // sorted and de-duplicated, at most 16
    public var requesterDeviceID: String?        // V3: the device whose session asked for a fill
    public var executorHostDeviceID: String?     // V3: the device hosting the executor
    public var sessionID: String?                // V3
    public var signature: Data                   // 64 bytes; empty until signed

    public init(origin: String, chainID: Data, seq: UInt64, prevHash: Data, atMilliseconds: UInt64, kind: VaultAuditKind,
                entryID: String? = nil, entryVersion: UInt64? = nil, labelDigest: Data? = nil, peerDeviceID: String? = nil,
                authorDeviceID: String? = nil, reason: String? = nil, fields: [String]? = nil,
                requesterDeviceID: String? = nil, executorHostDeviceID: String? = nil, sessionID: String? = nil,
                signature: Data = Data()) {
        self.origin = origin
        self.chainID = chainID
        self.seq = seq
        self.prevHash = prevHash
        self.atMilliseconds = atMilliseconds
        self.kind = kind
        self.entryID = entryID
        self.entryVersion = entryVersion
        self.labelDigest = labelDigest
        self.peerDeviceID = peerDeviceID
        self.authorDeviceID = authorDeviceID
        self.reason = reason
        self.fields = fields
        self.requesterDeviceID = requesterDeviceID
        self.executorHostDeviceID = executorHostDeviceID
        self.sessionID = sessionID
        self.signature = signature
    }

    /// `CBOREncoder(wireDialect: .v1)` of every field but `signature`, nil fields left out, `fields`
    /// normalised. Throws over a cap (each string at most 128 UTF-8 bytes, `reason` 64, `fields` 16
    /// entries, the whole at most `maximumCanonicalBytes`).
    public func canonicalBytes() throws -> Data {
        try validate()
        let body = CanonicalBody(
            origin: origin, chainID: chainID, seq: seq, prevHash: prevHash,
            atMilliseconds: atMilliseconds, kind: kind.rawValue, entryID: entryID,
            entryVersion: entryVersion, labelDigest: labelDigest, peerDeviceID: peerDeviceID,
            authorDeviceID: authorDeviceID, reason: reason,
            fields: Self.normalizedFields(fields), requesterDeviceID: requesterDeviceID,
            executorHostDeviceID: executorHostDeviceID, sessionID: sessionID)
        let encoded = try CBOREncoder(wireDialect: .v1).encode(body)
        guard encoded.count <= Self.maximumCanonicalBytes else {
            throw VaultAuditEventError.canonicalEncodingTooLarge(count: encoded.count)
        }
        return encoded
    }

    /// SHA-256 of `canonicalBytes()`.
    public func eventHash() throws -> Data {
        Data(SHA256.hash(data: try canonicalBytes()))
    }

    /// Signs `signingDomain + canonicalBytes()`. Throws when a cap is exceeded, when `sign` throws,
    /// or when `sign` returns anything but a 64-byte signature.
    public func signed(with sign: (Data) throws -> Data) throws -> VaultAuditEvent {
        let signature = try sign(Self.signingDomain + (try canonicalBytes()))
        guard signature.count == Self.signatureByteCount else {
            throw VaultAuditEventError.badSignatureLength(count: signature.count)
        }
        var copy = self
        copy.signature = signature
        return copy
    }

    /// Fails closed on a key or signature of the wrong length.
    public func verify(signingPublicKey: Data) -> Bool {
        guard signingPublicKey.count == Self.signingPublicKeyByteCount,
              signature.count == Self.signatureByteCount,
              let canonical = try? canonicalBytes()
        else { return false }
        return DeviceIdentity.verify(
            signature, of: Self.signingDomain + canonical, publicKey: signingPublicKey)
    }

    /// Decodes `payload` (`Self.decode`-style, nil-tolerant); true only for an event whose
    /// `kind.isFillEvent` and whose `requesterDeviceID` or `executorHostDeviceID` is `guestDeviceID`.
    /// Does not verify the signature: it decides only which recipient may see the event.
    public static func admitsGuest(payload: Data, guestDeviceID: String) -> Bool {
        guard !guestDeviceID.isEmpty, let event = decode(payload: payload), event.kind.isFillEvent
        else { return false }
        return event.requesterDeviceID == guestDeviceID || event.executorHostDeviceID == guestDeviceID
    }

    // MARK: Package helpers

    package static let signatureByteCount = 64
    package static let signingPublicKeyByteCount = 32
    package static let chainIDByteCount = AuditChain.chainIDByteCount
    package static let hashByteCount = AuditChain.hashByteCount
    package static let maximumStringBytes = 128
    package static let maximumReasonBytes = 64
    package static let maximumFieldCount = 16
    /// The `vault.audit` channel's payload cap (`CastChannelRegistry`, W1). A payload above it is
    /// refused before it is parsed.
    package static let maximumPayloadBytes = 4096
    /// Nesting the event's wire form never exceeds (map, then a list or a `Data` array).
    package static let maximumPayloadDepth = 4

    /// The domain of `labelDigest(of:entryID:)`.
    package static let labelDigestDomain = Data("hydrangea-vault-label-v1".utf8) + Data([0])

    /// The only trace of a label an event may carry: SHA-256 of `labelDigestDomain`, the entry's
    /// lowercase UUID in UTF-8, a zero byte, then the label's UTF-8. (Review fixes 2026-11-13, item
    /// 10) Salted with the entry ID: the event reaches every member holding the capability at
    /// control scope, members outside the entry's delivery included, and an unsalted digest let a
    /// dictionary of common service names recover which services the user keeps. Still a digest:
    /// the same label on the same entry digests the same, so a rename stays visible.
    package static func labelDigest(of label: String, entryID: String) -> Data {
        var bytes = labelDigestDomain
        bytes.append(Data(entryID.lowercased().utf8))
        bytes.append(0)
        bytes.append(Data(label.utf8))
        return Data(SHA256.hash(data: bytes))
    }

    /// Decodes a `vault.audit` cast payload, or nil. Total on hostile bytes: a payload over
    /// `maximumPayloadBytes` is refused unparsed, the CBOR is first walked by a bounded checker that
    /// refuses any length longer than the bytes that remain, any float, tag or indefinite length,
    /// and any nesting over `maximumPayloadDepth` (the shared parser would otherwise trap or
    /// allocate on a sender-chosen length), and every cap is enforced by `init(from:)`.
    /// Prefer this to `CastPayload.decode(_:)`, which skips the checker.
    package static func decode(payload: Data) -> VaultAuditEvent? {
        guard payload.count <= maximumPayloadBytes,
              AuditPayloadPreflight.isAcceptable(payload, maximumDepth: maximumPayloadDepth)
        else { return nil }
        return try? CBORDecoder().decode(VaultAuditEvent.self, from: payload)
    }

    /// Sorted by UTF-8 bytes, byte-identical duplicates removed; an empty or nil list is nil.
    package static func normalizedFields(_ values: [String]?) -> [String]? {
        guard let values, !values.isEmpty else { return nil }
        let sorted = values
            .map { (bytes: Array($0.utf8), value: $0) }
            .sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        var result: [String] = []
        result.reserveCapacity(sorted.count)
        var previous: [UInt8]?
        for entry in sorted where entry.bytes != previous {
            result.append(entry.value)
            previous = entry.bytes
        }
        return result
    }

    /// Every cap but the canonical size.
    package func validate() throws {
        try Self.checkString(origin, field: "origin", limit: Self.maximumStringBytes)
        guard chainID.count == Self.chainIDByteCount else {
            throw VaultAuditEventError.wrongLength(field: "chainID", count: chainID.count)
        }
        guard seq >= 1 else { throw VaultAuditEventError.seqZero }
        guard prevHash.count == Self.hashByteCount else {
            throw VaultAuditEventError.wrongLength(field: "prevHash", count: prevHash.count)
        }
        try Self.checkString(kind.rawValue, field: "kind", limit: Self.maximumStringBytes)
        if let entryID {
            guard let uuid = UUID(uuidString: entryID), uuid.uuidString.lowercased() == entryID else {
                throw VaultAuditEventError.malformedEntryID
            }
        }
        if let labelDigest, labelDigest.count != Self.hashByteCount {
            throw VaultAuditEventError.wrongLength(field: "labelDigest", count: labelDigest.count)
        }
        try Self.checkOptional(peerDeviceID, field: "peerDeviceID", limit: Self.maximumStringBytes)
        try Self.checkOptional(authorDeviceID, field: "authorDeviceID", limit: Self.maximumStringBytes)
        try Self.checkOptional(reason, field: "reason", limit: Self.maximumReasonBytes)
        if let fields {
            guard fields.count <= Self.maximumFieldCount else {
                throw VaultAuditEventError.tooManyFields(count: fields.count)
            }
            for value in fields {
                try Self.checkString(value, field: "fields", limit: Self.maximumStringBytes)
            }
        }
        try Self.checkOptional(
            requesterDeviceID, field: "requesterDeviceID", limit: Self.maximumStringBytes)
        try Self.checkOptional(
            executorHostDeviceID, field: "executorHostDeviceID", limit: Self.maximumStringBytes)
        try Self.checkOptional(sessionID, field: "sessionID", limit: Self.maximumStringBytes)
        guard signature.count <= Self.signatureByteCount else {
            throw VaultAuditEventError.badSignatureLength(count: signature.count)
        }
    }

    private static func checkOptional(_ value: String?, field: String, limit: Int) throws {
        if let value { try checkString(value, field: field, limit: limit) }
    }

    private static func checkString(_ value: String, field: String, limit: Int) throws {
        guard !value.isEmpty else { throw VaultAuditEventError.emptyValue(field: field) }
        guard value.utf8.count <= limit else {
            throw VaultAuditEventError.valueTooLong(field: field, limit: limit)
        }
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case origin, chainID, seq, prevHash, atMilliseconds, kind, entryID, entryVersion
        case labelDigest, peerDeviceID, authorDeviceID, reason, fields, requesterDeviceID
        case executorHostDeviceID, sessionID, signature
    }

    /// The signed map: every field but `signature`. Keys are spelled once here; the encoder orders
    /// them, and nil values are left out.
    private struct CanonicalBody: Encodable {
        let origin: String
        let chainID: Data
        let seq: UInt64
        let prevHash: Data
        let atMilliseconds: UInt64
        let kind: String
        let entryID: String?
        let entryVersion: UInt64?
        let labelDigest: Data?
        let peerDeviceID: String?
        let authorDeviceID: String?
        let reason: String?
        let fields: [String]?
        let requesterDeviceID: String?
        let executorHostDeviceID: String?
        let sessionID: String?

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(origin, forKey: .origin)
            try c.encode(chainID, forKey: .chainID)
            try c.encode(seq, forKey: .seq)
            try c.encode(prevHash, forKey: .prevHash)
            try c.encode(atMilliseconds, forKey: .atMilliseconds)
            try c.encode(kind, forKey: .kind)
            try c.encodeIfPresent(entryID, forKey: .entryID)
            try c.encodeIfPresent(entryVersion, forKey: .entryVersion)
            try c.encodeIfPresent(labelDigest, forKey: .labelDigest)
            try c.encodeIfPresent(peerDeviceID, forKey: .peerDeviceID)
            try c.encodeIfPresent(authorDeviceID, forKey: .authorDeviceID)
            try c.encodeIfPresent(reason, forKey: .reason)
            try c.encodeIfPresent(fields, forKey: .fields)
            try c.encodeIfPresent(requesterDeviceID, forKey: .requesterDeviceID)
            try c.encodeIfPresent(executorHostDeviceID, forKey: .executorHostDeviceID)
            try c.encodeIfPresent(sessionID, forKey: .sessionID)
        }
    }

    /// Refuses (throws) any event that breaks a cap other than the canonical size. `Data` fields are
    /// read as integer lists first and range-checked, because the shared decoder narrows an integer
    /// to `UInt8` with a trapping conversion; the JSON form (base64) falls back to `Data`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let event = VaultAuditEvent(
            origin: try c.decode(String.self, forKey: .origin),
            chainID: try Self.decodeBytes(c, .chainID),
            seq: try c.decode(UInt64.self, forKey: .seq),
            prevHash: try Self.decodeBytes(c, .prevHash),
            atMilliseconds: try c.decode(UInt64.self, forKey: .atMilliseconds),
            kind: VaultAuditKind(rawValue: try c.decode(String.self, forKey: .kind)),
            entryID: try c.decodeIfPresent(String.self, forKey: .entryID),
            entryVersion: try c.decodeIfPresent(UInt64.self, forKey: .entryVersion),
            labelDigest: try Self.decodeBytesIfPresent(c, .labelDigest),
            peerDeviceID: try c.decodeIfPresent(String.self, forKey: .peerDeviceID),
            authorDeviceID: try c.decodeIfPresent(String.self, forKey: .authorDeviceID),
            reason: try c.decodeIfPresent(String.self, forKey: .reason),
            fields: try c.decodeIfPresent([String].self, forKey: .fields),
            requesterDeviceID: try c.decodeIfPresent(String.self, forKey: .requesterDeviceID),
            executorHostDeviceID: try c.decodeIfPresent(String.self, forKey: .executorHostDeviceID),
            sessionID: try c.decodeIfPresent(String.self, forKey: .sessionID),
            signature: try Self.decodeBytesIfPresent(c, .signature) ?? Data())
        do {
            try event.validate()
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "vault audit event exceeds limits: \(error)"))
        }
        self = event
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(origin, forKey: .origin)
        try c.encode(chainID, forKey: .chainID)
        try c.encode(seq, forKey: .seq)
        try c.encode(prevHash, forKey: .prevHash)
        try c.encode(atMilliseconds, forKey: .atMilliseconds)
        try c.encode(kind.rawValue, forKey: .kind)
        try c.encodeIfPresent(entryID, forKey: .entryID)
        try c.encodeIfPresent(entryVersion, forKey: .entryVersion)
        try c.encodeIfPresent(labelDigest, forKey: .labelDigest)
        try c.encodeIfPresent(peerDeviceID, forKey: .peerDeviceID)
        try c.encodeIfPresent(authorDeviceID, forKey: .authorDeviceID)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(fields, forKey: .fields)
        try c.encodeIfPresent(requesterDeviceID, forKey: .requesterDeviceID)
        try c.encodeIfPresent(executorHostDeviceID, forKey: .executorHostDeviceID)
        try c.encodeIfPresent(sessionID, forKey: .sessionID)
        try c.encode(signature, forKey: .signature)
    }

    private static func decodeBytes(
        _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
    ) throws -> Data {
        if let integers = try? c.decode([UInt64].self, forKey: key) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(integers.count)
            for value in integers {
                guard value <= UInt64(UInt8.max) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: key, in: c, debugDescription: "byte out of range")
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            }
            return Data(bytes)
        }
        return try c.decode(Data.self, forKey: key)
    }

    private static func decodeBytesIfPresent(
        _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
    ) throws -> Data? {
        guard c.contains(key), !(try c.decodeNil(forKey: key)) else { return nil }
        return try decodeBytes(c, key)
    }
}

/// Why a `VaultAuditEvent` could not be encoded, signed or decoded.
package enum VaultAuditEventError: Error, Sendable, Equatable {
    case emptyValue(field: String)
    case valueTooLong(field: String, limit: Int)
    case wrongLength(field: String, count: Int)
    case tooManyFields(count: Int)
    case malformedEntryID
    case seqZero
    case badSignatureLength(count: Int)
    case canonicalEncodingTooLarge(count: Int)
}

/// A bounded structural check of CBOR bytes, run before the shared parser sees an audit payload.
/// Accepts only definite-length unsigned and negative integers, byte and text strings, arrays,
/// maps, booleans, null and undefined, nested at most `maximumDepth` deep, with every length and
/// count no larger than the bytes that remain, and nothing after the one top-level item. Every
/// length it accepts therefore fits in `Int` and in the input, so the parser neither traps on a
/// conversion nor reserves memory a sender chose.
package enum AuditPayloadPreflight {
    package static func isAcceptable(_ data: Data, maximumDepth: Int) -> Bool {
        let bytes = [UInt8](data)
        var cursor = 0
        guard item(bytes, &cursor, depth: 1, maximumDepth: maximumDepth) else { return false }
        return cursor == bytes.count
    }

    private static func item(
        _ bytes: [UInt8], _ cursor: inout Int, depth: Int, maximumDepth: Int
    ) -> Bool {
        guard depth <= maximumDepth, cursor < bytes.count else { return false }
        let initial = bytes[cursor]
        cursor += 1
        let major = initial >> 5
        let info = initial & 0x1f
        switch major {
        case 0, 1:
            return argument(bytes, &cursor, info: info) != nil
        case 2, 3:
            guard let length = argument(bytes, &cursor, info: info),
                  length <= UInt64(bytes.count - cursor)
            else { return false }
            cursor += Int(truncatingIfNeeded: length)
            return true
        case 4, 5:
            guard let count = argument(bytes, &cursor, info: info) else { return false }
            let perEntry: UInt64 = major == 4 ? 1 : 2
            // Each item takes at least one byte.
            guard count <= UInt64(bytes.count - cursor) / perEntry else { return false }
            var remaining = count * perEntry
            while remaining > 0 {
                guard item(bytes, &cursor, depth: depth + 1, maximumDepth: maximumDepth) else {
                    return false
                }
                remaining -= 1
            }
            return true
        case 7:
            return info == 20 || info == 21 || info == 22 || info == 23
        default:
            return false  // tags (6)
        }
    }

    /// The head's argument, or nil for an indefinite length, a reserved value or truncation.
    private static func argument(_ bytes: [UInt8], _ cursor: inout Int, info: UInt8) -> UInt64? {
        let width: Int
        switch info {
        case 0..<24: return UInt64(info)
        case 24: width = 1
        case 25: width = 2
        case 26: width = 4
        case 27: width = 8
        default: return nil
        }
        guard bytes.count - cursor >= width else { return nil }
        var value: UInt64 = 0
        for offset in 0..<width { value = (value << 8) | UInt64(bytes[cursor + offset]) }
        cursor += width
        return value
    }
}
