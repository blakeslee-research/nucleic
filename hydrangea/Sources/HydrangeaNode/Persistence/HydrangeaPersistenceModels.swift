import Foundation

/// The eight versioned legacy sources covered by the Phase-7 persistence contract.
public enum HydrangeaPersistenceSourceID: String, Codable, Sendable, CaseIterable {
    case meshDispatch = "grdb.mesh_dispatch.v28"
    case sessionAttribution = "grdb.session.covalence_origin_device_id.v30"
    case sessionMirror = "userdefaults.nucleic.covalenceSessionMirror.v1"
    case settings = "userdefaults.nucleic.carbon.settings.v1"
    case credentialTombstones = "userdefaults.nucleic.credentialTombstones.v1"
    case pairedDevices = "file.paired-devices.v1"
    case hostIdentity = "secret.com.nucleic.host.identity.v1"
    case relayCredential = "secret.com.nucleic.host.relay-credential.v1"

    public var isSecret: Bool {
        self == .hostIdentity || self == .relayCredential
    }
}

public enum HydrangeaPersistenceGateState: String, Codable, Sendable, Equatable {
    /// Legal only at the Stage-7.3/7.4 intermediate boundaries for explicitly deferred consumers.
    case unused
    case blocked
    case preparing
    case verified
    case failed
}

public struct HydrangeaPersistenceFailure: Error, Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, Equatable {
        case legacyReadFailed
        case primaryReadFailed
        case legacyWriteFailed
        case primaryWriteFailed
        case verificationFailed
        case invalidMaterial
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

public enum HydrangeaPersistenceError: Error, Sendable, Equatable {
    case notPrepared([HydrangeaPersistenceSourceID])
    case sourceFailed(HydrangeaPersistenceSourceID, HydrangeaPersistenceFailure)
    case secretJournalForbidden(HydrangeaPersistenceSourceID)
}

public struct HydrangeaPersistenceGateSnapshot: Codable, Sendable, Equatable {
    public let source: HydrangeaPersistenceSourceID
    public let state: HydrangeaPersistenceGateState
    public let failure: HydrangeaPersistenceFailure?
    public let changedAt: Date

    public init(
        source: HydrangeaPersistenceSourceID,
        state: HydrangeaPersistenceGateState,
        failure: HydrangeaPersistenceFailure? = nil,
        changedAt: Date
    ) {
        self.source = source
        self.state = state
        self.failure = failure
        self.changedAt = changedAt
    }
}

/// Metadata produced only after both the authoritative legacy medium and node destination have
/// been freshly read and found semantically equal.
public struct HydrangeaPersistenceVerification: Codable, Sendable, Equatable {
    public let source: HydrangeaPersistenceSourceID
    public let sourceFingerprint: String
    public let destinationFingerprint: String
    public let recordCount: Int
    public let byteCount: Int
    public let verifiedAt: Date

    public init(
        source: HydrangeaPersistenceSourceID,
        sourceFingerprint: String,
        destinationFingerprint: String,
        recordCount: Int,
        byteCount: Int,
        verifiedAt: Date
    ) {
        self.source = source
        self.sourceFingerprint = sourceFingerprint
        self.destinationFingerprint = destinationFingerprint
        self.recordCount = recordCount
        self.byteCount = byteCount
        self.verifiedAt = verifiedAt
    }
}

/// Frozen Phase-7 layout below `HydrangeaNode.Configuration.durabilityStoreRoot`.
public struct HydrangeaPersistencePaths: Sendable, Equatable {
    public let durabilityStoreRoot: URL

    public init(durabilityStoreRoot: URL) {
        self.durabilityStoreRoot = durabilityStoreRoot
    }

    public var hydrangeaRoot: URL {
        durabilityStoreRoot.appendingPathComponent("hydrangea", isDirectory: true)
    }

    public var pairedDevices: URL {
        hydrangeaRoot.appendingPathComponent("identity/paired-devices.json")
    }

    public var credentialTombstones: URL {
        hydrangeaRoot.appendingPathComponent("credentials/tombstones.json")
    }

    public var meshDispatchQueue: URL {
        hydrangeaRoot.appendingPathComponent("dispatch/queue.json")
    }

    public var sessionAttribution: URL {
        hydrangeaRoot.appendingPathComponent("mirror/session-attribution.json")
    }

    public var sessionMirrors: URL {
        hydrangeaRoot.appendingPathComponent("mirror/session-mirrors.json")
    }

    public var settings: URL {
        hydrangeaRoot.appendingPathComponent("settings/settings.json")
    }

    public var importMarkers: URL {
        hydrangeaRoot.appendingPathComponent("settings/import-markers.json")
    }

    public var rollbackJournal: URL {
        hydrangeaRoot.appendingPathComponent("settings/rollback-journal.json")
    }
}

/// One non-secret legacy-first mutation intent. Secret source IDs are structurally rejected so
/// secret bytes can never enter the JSON rollback journal.
public struct HydrangeaRollbackJournalEntry: Codable, Sendable, Equatable {
    public let source: HydrangeaPersistenceSourceID
    public let legacyFingerprintBeforeWrite: String
    public let intendedDocument: Data
    public let createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case source
        case legacyFingerprintBeforeWrite
        case intendedDocument
        case createdAt
    }

    public init(
        source: HydrangeaPersistenceSourceID,
        legacyFingerprintBeforeWrite: String,
        intendedDocument: Data,
        createdAt: Date
    ) throws {
        guard !source.isSecret else {
            throw HydrangeaPersistenceError.secretJournalForbidden(source)
        }
        self.source = source
        self.legacyFingerprintBeforeWrite = legacyFingerprintBeforeWrite
        self.intendedDocument = intendedDocument
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            source: container.decode(HydrangeaPersistenceSourceID.self, forKey: .source),
            legacyFingerprintBeforeWrite: container.decode(
                String.self, forKey: .legacyFingerprintBeforeWrite),
            intendedDocument: container.decode(Data.self, forKey: .intendedDocument),
            createdAt: container.decode(Date.self, forKey: .createdAt))
    }
}

public struct HydrangeaRollbackJournal: Codable, Sendable, Equatable {
    public var entries: [HydrangeaRollbackJournalEntry]

    public init(entries: [HydrangeaRollbackJournalEntry] = []) {
        self.entries = entries.sorted { $0.source.rawValue < $1.source.rawValue }
    }
}

/// Presence-bearing payload used by document journal entries. An absent legacy value is a
/// mutation in its own right (for example, deleting a defaults key), so it cannot be represented
/// by an empty byte buffer or by omitting the journal entry.
public struct HydrangeaJournaledDocument: Codable, Sendable, Equatable {
    public let document: Data?

    public init(document: Data?) {
        self.document = document
    }
}
