import Foundation

public enum HydrangeaStorageMode: String, Codable, Sendable, CaseIterable {
    case all
    case optimize
}

public enum HydrangeaSettingsField: String, Codable, Sendable, CaseIterable {
    case storageMode
    case diskCapGiB
    case snapshotSeconds
    case relayAllowed
    case paranoidMode
}

public enum HydrangeaSettingsValidationError: Error, Sendable, Equatable {
    case diskCapGiBOutOfRange(Int)
    case snapshotSecondsOutOfRange(Int)
    case conflictingReset(HydrangeaSettingsField)
    case revisionOverflow
}

/// Frozen legacy keys, values, and validation ranges. The carbon spellings are persistent ABI.
public enum HydrangeaNodeSettings {
    public static let storageModeKey = "nucleic.carbon.storageMode"
    public static let diskCapGiBKey = "nucleic.carbon.diskCapGiB"
    public static let snapshotSecondsKey = "nucleic.carbon.snapshotSeconds"
    public static let relayAllowedKey = "nucleic.carbon.relayAllowed"
    public static let paranoidModeKey = "nucleic.carbon.paranoidMode"

    public static let storageModeDefault = HydrangeaStorageMode.optimize
    public static let diskCapGiBDefault = 2
    public static let snapshotSecondsDefault = 20
    public static let relayAllowedDefault = true
    public static let paranoidModeDefault = false

    public static let diskCapGiBRange = 1...512
    public static let snapshotSecondsRange = 5...300
}

public struct HydrangeaSettingsSnapshot: Codable, Sendable, Equatable {
    public let storageMode: HydrangeaStorageMode
    public let diskCapGiB: Int
    public let snapshotSeconds: Int
    public let relayAllowed: Bool
    public let paranoidMode: Bool
    public let revision: UInt64

    public static let defaults = try! HydrangeaSettingsSnapshot(
        storageMode: HydrangeaNodeSettings.storageModeDefault,
        diskCapGiB: HydrangeaNodeSettings.diskCapGiBDefault,
        snapshotSeconds: HydrangeaNodeSettings.snapshotSecondsDefault,
        relayAllowed: HydrangeaNodeSettings.relayAllowedDefault,
        paranoidMode: HydrangeaNodeSettings.paranoidModeDefault,
        revision: 0)

    public init(
        storageMode: HydrangeaStorageMode,
        diskCapGiB: Int,
        snapshotSeconds: Int,
        relayAllowed: Bool,
        paranoidMode: Bool,
        revision: UInt64
    ) throws {
        guard HydrangeaNodeSettings.diskCapGiBRange.contains(diskCapGiB) else {
            throw HydrangeaSettingsValidationError.diskCapGiBOutOfRange(diskCapGiB)
        }
        guard HydrangeaNodeSettings.snapshotSecondsRange.contains(snapshotSeconds) else {
            throw HydrangeaSettingsValidationError.snapshotSecondsOutOfRange(snapshotSeconds)
        }
        self.storageMode = storageMode
        self.diskCapGiB = diskCapGiB
        self.snapshotSeconds = snapshotSeconds
        self.relayAllowed = relayAllowed
        self.paranoidMode = paranoidMode
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case storageMode, diskCapGiB, snapshotSeconds, relayAllowed, paranoidMode, revision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            storageMode: container.decode(HydrangeaStorageMode.self, forKey: .storageMode),
            diskCapGiB: container.decode(Int.self, forKey: .diskCapGiB),
            snapshotSeconds: container.decode(Int.self, forKey: .snapshotSeconds),
            relayAllowed: container.decode(Bool.self, forKey: .relayAllowed),
            paranoidMode: container.decode(Bool.self, forKey: .paranoidMode),
            revision: container.decode(UInt64.self, forKey: .revision))
    }

    public func applying(_ patch: HydrangeaSettingsPatch) throws -> HydrangeaSettingsSnapshot {
        try patch.validate()
        guard revision < UInt64.max else {
            throw HydrangeaSettingsValidationError.revisionOverflow
        }
        var storageMode = storageMode
        var diskCapGiB = diskCapGiB
        var snapshotSeconds = snapshotSeconds
        var relayAllowed = relayAllowed
        var paranoidMode = paranoidMode

        if patch.reset.contains(.storageMode) {
            storageMode = HydrangeaNodeSettings.storageModeDefault
        }
        if patch.reset.contains(.diskCapGiB) {
            diskCapGiB = HydrangeaNodeSettings.diskCapGiBDefault
        }
        if patch.reset.contains(.snapshotSeconds) {
            snapshotSeconds = HydrangeaNodeSettings.snapshotSecondsDefault
        }
        if patch.reset.contains(.relayAllowed) {
            relayAllowed = HydrangeaNodeSettings.relayAllowedDefault
        }
        if patch.reset.contains(.paranoidMode) {
            paranoidMode = HydrangeaNodeSettings.paranoidModeDefault
        }

        if let value = patch.storageMode { storageMode = value }
        if let value = patch.diskCapGiB { diskCapGiB = value }
        if let value = patch.snapshotSeconds { snapshotSeconds = value }
        if let value = patch.relayAllowed { relayAllowed = value }
        if let value = patch.paranoidMode { paranoidMode = value }

        return try HydrangeaSettingsSnapshot(
            storageMode: storageMode, diskCapGiB: diskCapGiB,
            snapshotSeconds: snapshotSeconds, relayAllowed: relayAllowed,
            paranoidMode: paranoidMode, revision: revision + 1)
    }
}

/// Optional values mean “unchanged”; `reset` is the only way to restore a missing legacy key's
/// frozen default, so absence can never be confused with a no-op patch.
public struct HydrangeaSettingsPatch: Codable, Sendable, Equatable {
    public let storageMode: HydrangeaStorageMode?
    public let diskCapGiB: Int?
    public let snapshotSeconds: Int?
    public let relayAllowed: Bool?
    public let paranoidMode: Bool?
    public let reset: Set<HydrangeaSettingsField>

    public init(
        storageMode: HydrangeaStorageMode? = nil,
        diskCapGiB: Int? = nil,
        snapshotSeconds: Int? = nil,
        relayAllowed: Bool? = nil,
        paranoidMode: Bool? = nil,
        reset: Set<HydrangeaSettingsField> = []
    ) {
        self.storageMode = storageMode
        self.diskCapGiB = diskCapGiB
        self.snapshotSeconds = snapshotSeconds
        self.relayAllowed = relayAllowed
        self.paranoidMode = paranoidMode
        self.reset = reset
    }

    private enum CodingKeys: String, CodingKey {
        case storageMode, diskCapGiB, snapshotSeconds, relayAllowed, paranoidMode, reset
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.storageMode = try container.decodeIfPresent(
            HydrangeaStorageMode.self, forKey: .storageMode)
        self.diskCapGiB = try container.decodeIfPresent(Int.self, forKey: .diskCapGiB)
        self.snapshotSeconds = try container.decodeIfPresent(Int.self, forKey: .snapshotSeconds)
        self.relayAllowed = try container.decodeIfPresent(Bool.self, forKey: .relayAllowed)
        self.paranoidMode = try container.decodeIfPresent(Bool.self, forKey: .paranoidMode)
        self.reset = Set(try container.decodeIfPresent(
            [HydrangeaSettingsField].self, forKey: .reset) ?? [])
        try validate()
    }

    public func encode(to encoder: any Encoder) throws {
        try validate()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(storageMode, forKey: .storageMode)
        try container.encodeIfPresent(diskCapGiB, forKey: .diskCapGiB)
        try container.encodeIfPresent(snapshotSeconds, forKey: .snapshotSeconds)
        try container.encodeIfPresent(relayAllowed, forKey: .relayAllowed)
        try container.encodeIfPresent(paranoidMode, forKey: .paranoidMode)
        try container.encode(reset.sorted { $0.rawValue < $1.rawValue }, forKey: .reset)
    }

    fileprivate func validate() throws {
        let changes: [(HydrangeaSettingsField, Bool)] = [
            (.storageMode, storageMode != nil),
            (.diskCapGiB, diskCapGiB != nil),
            (.snapshotSeconds, snapshotSeconds != nil),
            (.relayAllowed, relayAllowed != nil),
            (.paranoidMode, paranoidMode != nil),
        ]
        for (field, changed) in changes {
            if changed && reset.contains(field) {
                throw HydrangeaSettingsValidationError.conflictingReset(field)
            }
        }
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
    }
}

/// Evacuation's user settings (docs/HYDRANGEA_EVACUATION_B1_PLAN.md §2.2, N1). The key names are
/// what a host persists them under; they are not fields of the revisioned snapshot above, which
/// stays byte-compatible with the frozen carbon settings. A host reads its stored value and hands
/// it to the node (`HydrangeaNode.setFailureDomain(_:)`, the evacuation delegate).
extension HydrangeaNodeSettings {
    /// The user's "Location group": an opaque label such as `home` or `office-sf` (a `String?`, nil
    /// by default). Normalized by `HydrangeaFailureDomain.normalized`. Never derived from a network
    /// name or a location (AGENT_EVACUATION R17).
    public static let failureDomainKey = "nucleic.mesh.failureDomain"
    public static let failureDomainDefault: String? = nil

    /// Hosts the user prefers as refuges, in order (a `[String]`, empty by default).
    public static let preferredRefugeHostIDsKey = "nucleic.evacuation.preferredRefugeHostIDs"
}
