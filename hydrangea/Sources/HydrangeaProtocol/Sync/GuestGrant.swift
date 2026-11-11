import Foundation

/// Whether a paired device is one of the owner's own devices or a guest (tenancy plan §3.4). A
/// separate axis from `PeerKind`: kind is self-declared, trust is what the pairing user decided.
///
/// Raw-string-backed like `PeerKind`, so a future value decodes to its raw value rather than
/// throwing and round-trips unchanged. Absent on the wire means `.member`, which is how every
/// record from a build that predates the field reads. Anything that is not exactly `.member` is
/// treated as a guest (`isGuest`), so an unknown future value fails closed.
public struct DeviceTrust: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// One of the owner's own devices: behaves exactly as every pin did before guests existed.
    public static let member = DeviceTrust(rawValue: "member")
    /// A third-party program or device: its rights are its `GuestGrant` and nothing its declared
    /// kind would otherwise imply.
    public static let guest = DeviceTrust(rawValue: "guest")

    /// `true` for everything except `.member`, including a value this build does not know.
    public var isGuest: Bool { self != .member }

    /// The trust a pin or roster entry carries, reading an absent value as `.member`.
    public static func resolved(_ trust: DeviceTrust?) -> DeviceTrust { trust ?? .member }
}

/// One right a guest holds (tenancy plan §3.3). An open string set, like `PeerKind`: an unknown
/// grant decodes to its raw value, round-trips unchanged, and opens nothing (its scope floor is the
/// lowest, `.view`, and no recipient site checks for it).
public struct DeviceGrant: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Session lists, transcripts, dashboards, presence and read-only settings for the granted
    /// projects.
    public static let meshView = DeviceGrant(rawValue: "mesh.view")
    /// Starting chats, input, interrupt, stop, and approvals on sessions the guest started.
    public static let meshDispatch = DeviceGrant(rawValue: "mesh.dispatch")
    /// Being ranked as a runner and owning sessions dispatched to it.
    public static let meshRunner = DeviceGrant(rawValue: "mesh.runner")
    /// Receiving sealed credentials of the kinds the grant lists.
    public static let credentialsReceive = DeviceGrant(rawValue: "credentials.receive")

    /// The grants this build knows, in the order the tenancy plan lists them.
    public static let known: [DeviceGrant] = [
        .meshView, .meshDispatch, .meshRunner, .credentialsReceive,
    ]

    /// The `DeviceScope` the serving device must pin for this grant to be usable. An unknown grant
    /// has the lowest floor, so it can never raise a guest's scope.
    public var scopeFloor: DeviceScope {
        switch rawValue {
        case "mesh.dispatch", "mesh.runner": return .control
        case "credentials.receive": return .approve
        default: return .view
        }
    }
}

/// The unsigned rights a pairing or grant-editing UI picks for a guest: what becomes a
/// `GuestGrant` once a member signs it. Lists are normalized on construction (sorted by UTF-8
/// bytes, duplicates removed) and decoding enforces the same caps as `GuestGrant`.
public struct GuestGrantTerms: Sendable, Codable, Equatable, Hashable {
    public let grants: [DeviceGrant]
    /// Project identities, or `GuestGrant.allProjects` for every project.
    public let projects: [String]
    /// Credential kinds, meaningful with `DeviceGrant.credentialsReceive`.
    public let kinds: [String]

    public init(grants: [DeviceGrant], projects: [String] = [], kinds: [String] = []) {
        self.grants = GuestGrant.normalizedGrants(grants)
        self.projects = GuestGrant.normalizedStrings(projects)
        self.kinds = GuestGrant.normalizedStrings(kinds)
    }

    /// The highest floor among the grants; `.view` when there are none.
    public var scopeFloor: DeviceScope { GuestGrant.highestScopeFloor(of: grants) }

    private enum CodingKeys: String, CodingKey { case grants, projects, kinds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let grants = try c.decodeIfPresent([DeviceGrant].self, forKey: .grants) ?? []
        let projects = try c.decodeIfPresent([String].self, forKey: .projects) ?? []
        let kinds = try c.decodeIfPresent([String].self, forKey: .kinds) ?? []
        do {
            try GuestGrant.validateLists(grants: grants, projects: projects, kinds: kinds)
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "guest grant terms exceed limits: \(error)"))
        }
        self.init(grants: grants, projects: projects, kinds: kinds)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(grants, forKey: .grants)
        try c.encode(projects, forKey: .projects)
        try c.encode(kinds, forKey: .kinds)
    }
}

/// Why a `GuestGrant` could not be encoded for signing (or was refused on decode).
public enum GuestGrantError: Error, Sendable, Equatable {
    /// A list holds more entries than its cap allows (counted before de-duplication).
    case tooManyEntries(field: String, count: Int, limit: Int)
    /// A string is longer, in UTF-8 bytes, than its cap allows.
    case valueTooLong(field: String, limit: Int)
    /// A required string, or an entry of a list, is empty.
    case emptyValue(field: String)
    /// The signature carried more bytes than an Ed25519 signature has.
    case signatureTooLong(count: Int)
    /// The canonical encoding exceeds `GuestGrant.maximumCanonicalBytes`.
    case canonicalEncodingTooLarge(count: Int)
}

/// The signed record of what a guest may do (tenancy plan §3.3): issued by a member device,
/// verified by every member against the issuer's pinned Ed25519 signing key, so a guest cannot
/// forge or widen its own grant through gossip, and every member enforces the same grant without a
/// shared database. A higher `revision` from any member replaces a lower one (`supersedes(_:)`);
/// revocation is the existing roster tombstone, which dominates.
///
/// **Signature.** Ed25519 over `signingDomain` followed by `canonicalBytes()`. The signature itself
/// is not part of the signed bytes.
///
/// **Canonical bytes.** `CBOREncoder(wireDialect: .v1)` of a seven-key map whose three lists are
/// normalized (sorted by UTF-8 bytes, duplicates removed). The encoder sorts map keys by their
/// encoded bytes (RFC 8949 §4.2.1 core deterministic order), so the key order is fixed:
/// `kinds`, `grants`, `deviceID`, `projects`, `revision`, `grantedBy`, `grantedAtMilliseconds`.
/// Integers use the shortest form; lists and strings are definite-length; no floats, no tags.
/// The corpus `hydrangea/fixtures/guest-grant/v1` pins these bytes.
///
/// **Caps** (enforced on decode, by `canonicalBytes()`, and therefore by `signed(by:)` and
/// `verify(signingPublicKey:)`):
/// - `grants`: at most 16 entries (`maximumGrantCount`);
/// - `projects`: at most 128 entries (`maximumProjectCount`);
/// - `kinds`: at most 64 entries (`maximumKindCount`);
/// - each list entry: 1 to 256 UTF-8 bytes (`maximumEntryBytes`);
/// - `deviceID` and `grantedBy`: 1 to 128 UTF-8 bytes (`maximumIdentifierBytes`);
/// - `signature`: at most 64 bytes on decode; `verify` requires exactly 64;
/// - the canonical encoding: at most 16 KiB (`maximumCanonicalBytes`; not checked on decode).
/// List counts are checked on the raw decoded lists, before de-duplication, so a padded list is
/// refused rather than silently shrunk.
///
/// Verification fails closed: any malformed field, cap violation, wrong key or signature length,
/// or encoding failure returns `false`.
public struct GuestGrant: Sendable, Codable, Equatable, Hashable {
    /// Domain separation for the signed bytes: `hydrangea-guest-grant-v1` and a NUL byte.
    public static let signingDomain = Data("hydrangea-guest-grant-v1".utf8) + Data([0])

    /// The `projects` entry that means every project.
    public static let allProjects = "all"

    public static let maximumGrantCount = 16
    public static let maximumProjectCount = 128
    public static let maximumKindCount = 64
    public static let maximumEntryBytes = 256
    public static let maximumIdentifierBytes = 128
    public static let signatureByteCount = 64
    public static let signingPublicKeyByteCount = 32
    public static let maximumCanonicalBytes = 16_384

    /// The guest this grant is for.
    public let deviceID: String
    /// The rights granted, normalized.
    public let grants: [DeviceGrant]
    /// Project identities, or `allProjects`, normalized.
    public let projects: [String]
    /// Credential kinds for `credentials.receive`, normalized.
    public let kinds: [String]
    /// Monotonic per guest; a strictly higher revision replaces a lower one.
    public let revision: UInt64
    /// The device ID of the member that signed this grant; its pinned signing key verifies it.
    public let grantedBy: String
    /// When the grant was signed, in milliseconds since 1970.
    public let grantedAtMilliseconds: UInt64
    /// Ed25519 signature over `signingDomain + canonicalBytes()`. Empty until `signed(by:)`.
    public let signature: Data

    public init(
        deviceID: String,
        grants: [DeviceGrant],
        projects: [String],
        kinds: [String] = [],
        revision: UInt64,
        grantedBy: String,
        grantedAtMilliseconds: UInt64,
        signature: Data = Data()
    ) {
        self.deviceID = deviceID
        self.grants = Self.normalizedGrants(grants)
        self.projects = Self.normalizedStrings(projects)
        self.kinds = Self.normalizedStrings(kinds)
        self.revision = revision
        self.grantedBy = grantedBy
        self.grantedAtMilliseconds = grantedAtMilliseconds
        self.signature = signature
    }

    public init(
        deviceID: String,
        terms: GuestGrantTerms,
        revision: UInt64,
        grantedBy: String,
        grantedAtMilliseconds: UInt64,
        signature: Data = Data()
    ) {
        self.init(
            deviceID: deviceID, grants: terms.grants, projects: terms.projects,
            kinds: terms.kinds, revision: revision, grantedBy: grantedBy,
            grantedAtMilliseconds: grantedAtMilliseconds, signature: signature)
    }

    /// Build and sign a grant in one step, with `grantedBy` set to the signer's `hostID`.
    public static func issue(
        to deviceID: String,
        terms: GuestGrantTerms,
        revision: UInt64,
        grantedAtMilliseconds: UInt64,
        by identity: DeviceIdentity
    ) throws -> GuestGrant {
        try GuestGrant(
            deviceID: deviceID, terms: terms, revision: revision, grantedBy: identity.hostID,
            grantedAtMilliseconds: grantedAtMilliseconds
        ).signed(by: identity)
    }

    /// The unsigned rights this grant carries.
    public var terms: GuestGrantTerms {
        GuestGrantTerms(grants: grants, projects: projects, kinds: kinds)
    }

    /// The highest scope floor among the grants; `.view` when there are none.
    public var scopeFloor: DeviceScope { Self.highestScopeFloor(of: grants) }

    /// Whether this grant names `grant`.
    public func holds(_ grant: DeviceGrant) -> Bool { grants.contains(grant) }

    /// Whether `projects` holds `allProjects`.
    public var coversAllProjects: Bool { projects.contains(Self.allProjects) }

    /// Whether the grant covers `project`, directly or through `allProjects`.
    public func covers(project: String) -> Bool {
        coversAllProjects || projects.contains(project)
    }

    /// Whether this grant replaces `other`: the same guest and a strictly higher revision. Says
    /// nothing about either signature; verify first.
    public func supersedes(_ other: GuestGrant) -> Bool {
        deviceID == other.deviceID && revision > other.revision
    }

    /// Deterministic v1 CBOR of everything except the signature, after normalization and cap
    /// checks. See the type's documentation for the key order.
    public func canonicalBytes() throws -> Data {
        try Self.validate(
            deviceID: deviceID, grants: grants, projects: projects, kinds: kinds,
            grantedBy: grantedBy, signature: signature)
        let body = CanonicalBody(
            kinds: Self.normalizedStrings(kinds),
            grants: Self.normalizedGrants(grants).map(\.rawValue),
            deviceID: deviceID,
            projects: Self.normalizedStrings(projects),
            revision: revision,
            grantedBy: grantedBy,
            grantedAtMilliseconds: grantedAtMilliseconds)
        let encoded = try CBOREncoder(wireDialect: .v1).encode(body)
        guard encoded.count <= Self.maximumCanonicalBytes else {
            throw GuestGrantError.canonicalEncodingTooLarge(count: encoded.count)
        }
        return encoded
    }

    /// `signingDomain` followed by `canonicalBytes()`: the exact bytes the signature covers.
    public func canonicalSigningBytes() throws -> Data {
        Self.signingDomain + (try canonicalBytes())
    }

    /// A copy of this grant signed with `identity`'s Ed25519 key. The caller is responsible for
    /// `grantedBy` naming that identity (`issue(to:terms:revision:grantedAtMilliseconds:by:)` does
    /// it for you). Throws when the grant exceeds a cap.
    public func signed(by identity: DeviceIdentity) throws -> GuestGrant {
        let signature = try identity.sign(try canonicalSigningBytes())
        return GuestGrant(
            deviceID: deviceID, grants: grants, projects: projects, kinds: kinds,
            revision: revision, grantedBy: grantedBy,
            grantedAtMilliseconds: grantedAtMilliseconds, signature: signature)
    }

    /// Whether `signature` is a valid Ed25519 signature by `signingPublicKey` over
    /// `signingDomain + canonicalBytes()`. Fails closed: a key that is not 32 bytes, a signature
    /// that is not 64 bytes, any cap violation or an encoding failure returns `false`.
    public func verify(signingPublicKey: Data) -> Bool {
        guard signingPublicKey.count == Self.signingPublicKeyByteCount,
              signature.count == Self.signatureByteCount,
              let message = try? canonicalSigningBytes()
        else { return false }
        return DeviceIdentity.verify(signature, of: message, publicKey: signingPublicKey)
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case deviceID, grants, projects, kinds, revision, grantedBy, grantedAtMilliseconds
        case signature
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let deviceID = try c.decode(String.self, forKey: .deviceID)
        let grants = try c.decode([DeviceGrant].self, forKey: .grants)
        let projects = try c.decode([String].self, forKey: .projects)
        let kinds = try c.decode([String].self, forKey: .kinds)
        let revision = try c.decode(UInt64.self, forKey: .revision)
        let grantedBy = try c.decode(String.self, forKey: .grantedBy)
        let grantedAtMilliseconds = try c.decode(UInt64.self, forKey: .grantedAtMilliseconds)
        let signature = try c.decode(Data.self, forKey: .signature)
        do {
            try Self.validate(
                deviceID: deviceID, grants: grants, projects: projects, kinds: kinds,
                grantedBy: grantedBy, signature: signature)
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "guest grant exceeds limits: \(error)"))
        }
        self.init(
            deviceID: deviceID, grants: grants, projects: projects, kinds: kinds,
            revision: revision, grantedBy: grantedBy,
            grantedAtMilliseconds: grantedAtMilliseconds, signature: signature)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(grants, forKey: .grants)
        try c.encode(projects, forKey: .projects)
        try c.encode(kinds, forKey: .kinds)
        try c.encode(revision, forKey: .revision)
        try c.encode(grantedBy, forKey: .grantedBy)
        try c.encode(grantedAtMilliseconds, forKey: .grantedAtMilliseconds)
        try c.encode(signature, forKey: .signature)
    }

    // MARK: Normalization and caps

    /// The signed map. Keys are spelled once here; the encoder orders them.
    private struct CanonicalBody: Encodable {
        let kinds: [String]
        let grants: [String]
        let deviceID: String
        let projects: [String]
        let revision: UInt64
        let grantedBy: String
        let grantedAtMilliseconds: UInt64
    }

    static func highestScopeFloor(of grants: [DeviceGrant]) -> DeviceScope {
        grants.map(\.scopeFloor).max() ?? .view
    }

    /// Sorted by UTF-8 bytes with byte-identical duplicates removed. Bytes rather than `String`
    /// comparison, which folds canonically equivalent spellings and would make the signed bytes
    /// depend on which spelling survived.
    static func normalizedStrings(_ values: [String]) -> [String] {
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

    static func normalizedGrants(_ grants: [DeviceGrant]) -> [DeviceGrant] {
        normalizedStrings(grants.map(\.rawValue)).map(DeviceGrant.init(rawValue:))
    }

    static func validateLists(
        grants: [DeviceGrant], projects: [String], kinds: [String]
    ) throws {
        try validateList(
            grants.map(\.rawValue), field: "grants", limit: maximumGrantCount)
        try validateList(projects, field: "projects", limit: maximumProjectCount)
        try validateList(kinds, field: "kinds", limit: maximumKindCount)
    }

    static func validate(
        deviceID: String, grants: [DeviceGrant], projects: [String], kinds: [String],
        grantedBy: String, signature: Data
    ) throws {
        try validateIdentifier(deviceID, field: "deviceID")
        try validateIdentifier(grantedBy, field: "grantedBy")
        try validateLists(grants: grants, projects: projects, kinds: kinds)
        guard signature.count <= signatureByteCount else {
            throw GuestGrantError.signatureTooLong(count: signature.count)
        }
    }

    private static func validateIdentifier(_ value: String, field: String) throws {
        guard !value.isEmpty else { throw GuestGrantError.emptyValue(field: field) }
        guard value.utf8.count <= maximumIdentifierBytes else {
            throw GuestGrantError.valueTooLong(field: field, limit: maximumIdentifierBytes)
        }
    }

    private static func validateList(_ values: [String], field: String, limit: Int) throws {
        guard values.count <= limit else {
            throw GuestGrantError.tooManyEntries(field: field, count: values.count, limit: limit)
        }
        for value in values {
            guard !value.isEmpty else { throw GuestGrantError.emptyValue(field: field) }
            guard value.utf8.count <= maximumEntryBytes else {
                throw GuestGrantError.valueTooLong(field: field, limit: maximumEntryBytes)
            }
        }
    }
}
