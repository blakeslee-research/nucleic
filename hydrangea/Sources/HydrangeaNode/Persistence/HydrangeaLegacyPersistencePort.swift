import Foundation

public enum HydrangeaVerifyingUserDefaultsError: Error, Sendable, Equatable {
    case synchronizationFailed
    case missingPersistentDomain(String)
    case typeMismatch(key: String, expected: String)
    case verificationMismatch(String)
}

/// A strict view of one injected defaults instance. Reads bypass registered defaults and the
/// process cache by consulting the named persistent domain. A mutation succeeds only after the
/// defaults implementation flushes and that raw domain contains the exact requested value.
public struct HydrangeaVerifyingUserDefaults: @unchecked Sendable {
    public let defaults: UserDefaults
    public let persistentDomainName: String
    private let synchronizeImplementation: () -> Bool
    private let persistentDomainImplementation: (String) -> [String: Any]?

    public init(defaults: UserDefaults, persistentDomainName: String) {
        self.defaults = defaults
        self.persistentDomainName = persistentDomainName
        self.synchronizeImplementation = { defaults.synchronize() }
        self.persistentDomainImplementation = { defaults.persistentDomain(forName: $0) }
    }

    /// Production spelling used at the composition root; the older explicit spelling remains
    /// source-compatible for existing adapters and fault tests.
    public init(defaults: UserDefaults, domainName: String) {
        self.init(defaults: defaults, persistentDomainName: domainName)
    }

    init(
        defaults: UserDefaults, persistentDomainName: String,
        synchronize: @escaping () -> Bool,
        persistentDomain: @escaping (String) -> [String: Any]?
    ) {
        self.defaults = defaults
        self.persistentDomainName = persistentDomainName
        self.synchronizeImplementation = synchronize
        self.persistentDomainImplementation = persistentDomain
    }

    public func data(forKey key: String) throws -> Data? {
        guard let value = persistentValue(forKey: key) else { return nil }
        guard let data = value as? Data else {
            throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                key: key, expected: "Data")
        }
        return data
    }

    public func string(forKey key: String) throws -> String? {
        guard let value = persistentValue(forKey: key) else { return nil }
        guard let string = value as? String else {
            throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                key: key, expected: "String")
        }
        return string
    }

    public func integer(forKey key: String) throws -> Int? {
        guard let value = persistentValue(forKey: key) else { return nil }
        guard let number = value as? NSNumber,
            String(cString: number.objCType) != "c"
        else {
            throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                key: key, expected: "Int")
        }
        return number.intValue
    }

    public func boolean(forKey key: String) throws -> Bool? {
        guard let value = persistentValue(forKey: key) else { return nil }
        guard let boolean = value as? Bool else {
            throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                key: key, expected: "Bool")
        }
        return boolean
    }

    public func set(_ value: Data, forKey key: String) throws {
        defaults.set(value, forKey: key)
        try verify(.data(value), forKey: key)
    }

    public func set(_ value: String, forKey key: String) throws {
        defaults.set(value, forKey: key)
        try verify(.string(value), forKey: key)
    }

    public func set(_ value: Int, forKey key: String) throws {
        defaults.set(value, forKey: key)
        try verify(.integer(value), forKey: key)
    }

    public func set(_ value: Bool, forKey key: String) throws {
        defaults.set(value, forKey: key)
        try verify(.boolean(value), forKey: key)
    }

    public func removeObject(forKey key: String) throws {
        defaults.removeObject(forKey: key)
        try verify(.absent, forKey: key)
    }

    private enum ExpectedValue {
        case absent
        case data(Data)
        case string(String)
        case integer(Int)
        case boolean(Bool)

        func matches(_ value: Any?) -> Bool {
            switch self {
            case .absent:
                return value == nil
            case .data(let expected):
                return (value as? Data) == expected
            case .string(let expected):
                return (value as? String) == expected
            case .integer(let expected):
                guard let number = value as? NSNumber,
                    String(cString: number.objCType) != "c"
                else { return false }
                return number.intValue == expected
            case .boolean(let expected):
                return (value as? Bool) == expected
            }
        }
    }

    private func persistentValue(forKey key: String) -> Any? {
        persistentDomainImplementation(persistentDomainName)?[key]
    }

    private func verify(_ expected: ExpectedValue, forKey key: String) throws {
        guard synchronizeImplementation() else {
            throw HydrangeaVerifyingUserDefaultsError.synchronizationFailed
        }
        guard let domain = persistentDomainImplementation(persistentDomainName) else {
            throw HydrangeaVerifyingUserDefaultsError.missingPersistentDomain(
                persistentDomainName)
        }
        guard expected.matches(domain[key]) else {
            throw HydrangeaVerifyingUserDefaultsError.verificationMismatch(key)
        }
    }
}

/// Presence-preserving snapshot of the five frozen legacy settings keys. `nil` means the key is
/// absent from the persistent domain and must remain distinguishable from its resolved default.
public struct HydrangeaLegacySettingsDocument: Codable, Sendable, Equatable {
    public let storageMode: HydrangeaStorageMode?
    public let diskCapGiB: Int?
    public let snapshotSeconds: Int?
    public let relayAllowed: Bool?
    public let paranoidMode: Bool?

    public init(
        storageMode: HydrangeaStorageMode?, diskCapGiB: Int?, snapshotSeconds: Int?,
        relayAllowed: Bool?, paranoidMode: Bool?
    ) throws {
        if let diskCapGiB,
            !HydrangeaNodeSettings.diskCapGiBRange.contains(diskCapGiB)
        {
            throw HydrangeaSettingsValidationError.diskCapGiBOutOfRange(diskCapGiB)
        }
        if let snapshotSeconds,
            !HydrangeaNodeSettings.snapshotSecondsRange.contains(snapshotSeconds)
        {
            throw HydrangeaSettingsValidationError.snapshotSecondsOutOfRange(snapshotSeconds)
        }
        self.storageMode = storageMode
        self.diskCapGiB = diskCapGiB
        self.snapshotSeconds = snapshotSeconds
        self.relayAllowed = relayAllowed
        self.paranoidMode = paranoidMode
    }

    private enum CodingKeys: String, CodingKey {
        case storageMode, diskCapGiB, snapshotSeconds, relayAllowed, paranoidMode
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            storageMode: container.decodeIfPresent(
                HydrangeaStorageMode.self, forKey: .storageMode),
            diskCapGiB: container.decodeIfPresent(Int.self, forKey: .diskCapGiB),
            snapshotSeconds: container.decodeIfPresent(Int.self, forKey: .snapshotSeconds),
            relayAllowed: container.decodeIfPresent(Bool.self, forKey: .relayAllowed),
            paranoidMode: container.decodeIfPresent(Bool.self, forKey: .paranoidMode))
    }

    public func resolvedSnapshot(revision: UInt64 = 0) throws -> HydrangeaSettingsSnapshot {
        try HydrangeaSettingsSnapshot(
            storageMode: storageMode ?? HydrangeaNodeSettings.storageModeDefault,
            diskCapGiB: diskCapGiB ?? HydrangeaNodeSettings.diskCapGiBDefault,
            snapshotSeconds: snapshotSeconds ?? HydrangeaNodeSettings.snapshotSecondsDefault,
            relayAllowed: relayAllowed ?? HydrangeaNodeSettings.relayAllowedDefault,
            paranoidMode: paranoidMode ?? HydrangeaNodeSettings.paranoidModeDefault,
            revision: revision)
    }
}

/// Strict reader/writer seam for the five settings keys. Every value comes from the raw domain,
/// and every mutation is independently flushed and verified by the shared wrapper.
public struct HydrangeaLegacySettingsReader: Sendable {
    private let defaults: HydrangeaVerifyingUserDefaults

    public init(defaults: HydrangeaVerifyingUserDefaults) {
        self.defaults = defaults
    }

    public func read() throws -> HydrangeaLegacySettingsDocument {
        let rawStorageMode = try defaults.string(forKey: HydrangeaNodeSettings.storageModeKey)
        let storageMode: HydrangeaStorageMode?
        if let rawStorageMode {
            guard let decoded = HydrangeaStorageMode(rawValue: rawStorageMode) else {
                throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                    key: HydrangeaNodeSettings.storageModeKey,
                    expected: "HydrangeaStorageMode")
            }
            storageMode = decoded
        } else {
            storageMode = nil
        }
        return try HydrangeaLegacySettingsDocument(
            storageMode: storageMode,
            diskCapGiB: defaults.integer(forKey: HydrangeaNodeSettings.diskCapGiBKey),
            snapshotSeconds: defaults.integer(
                forKey: HydrangeaNodeSettings.snapshotSecondsKey),
            relayAllowed: defaults.boolean(forKey: HydrangeaNodeSettings.relayAllowedKey),
            paranoidMode: defaults.boolean(forKey: HydrangeaNodeSettings.paranoidModeKey))
    }

    public func replace(with document: HydrangeaLegacySettingsDocument) throws {
        try replace(document.storageMode?.rawValue, forKey: HydrangeaNodeSettings.storageModeKey)
        try replace(document.diskCapGiB, forKey: HydrangeaNodeSettings.diskCapGiBKey)
        try replace(document.snapshotSeconds, forKey: HydrangeaNodeSettings.snapshotSecondsKey)
        try replace(document.relayAllowed, forKey: HydrangeaNodeSettings.relayAllowedKey)
        try replace(document.paranoidMode, forKey: HydrangeaNodeSettings.paranoidModeKey)
    }

    private func replace(_ value: String?, forKey key: String) throws {
        if let value { try defaults.set(value, forKey: key) }
        else { try defaults.removeObject(forKey: key) }
    }

    private func replace(_ value: Int?, forKey key: String) throws {
        if let value { try defaults.set(value, forKey: key) }
        else { try defaults.removeObject(forKey: key) }
    }

    private func replace(_ value: Bool?, forKey key: String) throws {
        if let value { try defaults.set(value, forKey: key) }
        else { try defaults.removeObject(forKey: key) }
    }
}

/// One row from the legacy session table's frozen attribution column. Null is retained so a
/// complete document distinguishes an existing local session from a deleted session row.
public struct HydrangeaLegacySessionAttribution: Codable, Sendable, Equatable {
    public let sessionID: String
    public let originDeviceID: String?

    public init(sessionID: String, originDeviceID: String?) {
        self.sessionID = sessionID
        self.originDeviceID = originDeviceID
    }
}

/// Strict app-supplied access to mutable rollback representations. Payloads are canonical bytes
/// for the source's format; secrets use the distinct `VerifiedSecretStore` ports and never pass
/// through this document interface.
public protocol HydrangeaLegacyPersistencePort: Sendable {
    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data?
    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws
}

public extension HydrangeaLegacyPersistencePort {
    /// Rejects accidental secret routing before an adapter can serialize secret material.
    static func requireDocumentSource(_ source: HydrangeaPersistenceSourceID) throws {
        guard !source.isSecret else {
            throw HydrangeaPersistenceError.secretJournalForbidden(source)
        }
    }
}
