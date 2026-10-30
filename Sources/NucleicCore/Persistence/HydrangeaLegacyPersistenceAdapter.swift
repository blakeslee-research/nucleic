import Foundation
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode
import HydrangeaCore
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

private let attributionLog = Logger(subsystem: "com.nucleic", category: "persistence")

public enum HydrangeaLegacyPersistenceAdapterError: Error, Sendable, Equatable {
    case invalidDocument(HydrangeaPersistenceSourceID, String)
    case duplicateRecord(HydrangeaPersistenceSourceID, String)
    case sessionSetMismatch
    case readBackMismatch(HydrangeaPersistenceSourceID)
}

/// Strict app-side bridge over the mutable rollback media. This declaration is intentionally
/// inert in Stage 7.2: no app or node construction site references it until the coordinator lands.
public actor HydrangeaLegacyPersistenceAdapter: HydrangeaLegacyPersistencePort {
    private struct PairedDeviceEnvelope: Codable {
        var devices: [PairedDevice]
        var tombstones: [MeshTombstone]
    }

    private let database: any SessionMetadataStore & MeshDispatchPersisting
    public nonisolated let verifyingDefaults: HydrangeaVerifyingUserDefaults
    private let sessionMirrorStore: HydrangeaSessionMirrorStore
    private let credentialTombstoneStore: CredentialTombstoneStore
    private let settingsReader: HydrangeaLegacySettingsReader
    private let pairedDevicesURL: URL
    /// Test seam: awaited after the attribution writes and before their read-back, the window in
    /// which a session delete can land between this reconciliation's snapshot and its verification.
    private var attributionBeforeReadBack: (@Sendable () async throws -> Void)?

    func setAttributionBeforeReadBackForTesting(_ hook: (@Sendable () async throws -> Void)?) {
        attributionBeforeReadBack = hook
    }

    public init(
        database: any SessionMetadataStore & MeshDispatchPersisting,
        verifyingDefaults: HydrangeaVerifyingUserDefaults,
        pairedDevicesURL: URL
    ) {
        self.database = database
        self.verifyingDefaults = verifyingDefaults
        self.sessionMirrorStore = HydrangeaSessionMirrorStore(
            defaults: verifyingDefaults.defaults)
        self.credentialTombstoneStore = CredentialTombstoneStore(
            defaults: verifyingDefaults.defaults)
        self.settingsReader = HydrangeaLegacySettingsReader(defaults: verifyingDefaults)
        self.pairedDevicesURL = pairedDevicesURL
    }

    /// Production-shaped construction: the same standard instance used by the old app, paired
    /// with the app's explicit bundle-identifier persistent domain.
    public static func live(
        database: any SessionMetadataStore & MeshDispatchPersisting,
        pairedDevicesURL: URL,
        persistentDomainName: String
    ) -> HydrangeaLegacyPersistenceAdapter {
        HydrangeaLegacyPersistenceAdapter(
            database: database,
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: .standard, persistentDomainName: persistentDomainName),
            pairedDevicesURL: pairedDevicesURL)
    }

    public func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        try Self.requireDocumentSource(source)
        switch source {
        case .meshDispatch:
            return try canonicalMeshDispatches(try await database.queuedMeshDispatches())
        case .sessionAttribution:
            return try canonicalAttributions(try await database.hydrangeaSessionAttributions())
        case .sessionMirror:
            return try canonicalSessionMirrorsFromDefaults()
        case .settings:
            return try canonical(settingsReader.read())
        case .credentialTombstones:
            return try canonicalCredentialTombstonesFromDefaults()
        case .pairedDevices:
            return try canonicalPairedDevicesFromDisk()
        case .hostIdentity, .relayCredential:
            throw HydrangeaPersistenceError.secretJournalForbidden(source)
        }
    }

    public func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        try Self.requireDocumentSource(source)
        switch source {
        case .meshDispatch:
            try await replaceMeshDispatches(document)
        case .sessionAttribution:
            try await replaceAttributions(document)
        case .sessionMirror:
            try replaceSessionMirrors(document)
        case .settings:
            try replaceSettings(document)
        case .credentialTombstones:
            try replaceCredentialTombstones(document)
        case .pairedDevices:
            try replacePairedDevices(document)
        case .hostIdentity, .relayCredential:
            throw HydrangeaPersistenceError.secretJournalForbidden(source)
        }
    }

    private func replaceMeshDispatches(_ document: Data?) async throws {
        let desired: [MeshDispatchRecord] = try decode(
            document ?? canonical([MeshDispatchRecord]()), source: .meshDispatch)
        try requireUnique(desired, source: .meshDispatch, key: \MeshDispatchRecord.id)
        let desiredByID = Dictionary(uniqueKeysWithValues: desired.map { ($0.id, $0) })
        let current = try await database.queuedMeshDispatches()
        for record in current where desiredByID[record.id] == nil {
            try await database.removeMeshDispatch(id: record.id)
        }
        for record in desired {
            try await database.enqueueMeshDispatch(record)
        }
        guard try canonicalMeshDispatches(try await database.queuedMeshDispatches())
            == canonicalMeshDispatches(desired)
        else {
            throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.meshDispatch)
        }
    }

    private func replaceAttributions(_ document: Data?) async throws {
        let documentRows: [HydrangeaLegacySessionAttribution] = try decode(
            document ?? canonical([HydrangeaLegacySessionAttribution]()),
            source: .sessionAttribution)
        try requireUnique(
            documentRows, source: .sessionAttribution,
            key: \HydrangeaLegacySessionAttribution.sessionID)
        let current = try await database.hydrangeaSessionAttributions()
        // A session deleted after the node document last named it has no row left to attribute.
        // Dropping it is the document catching up with the database, not a mismatch; throwing
        // here would fail the whole persistence gate over a delete racing a new chat.
        let liveSessionIDs = Set(current.map(\.sessionID))
        let desired = documentRows.filter { liveSessionIDs.contains($0.sessionID) }
        if desired.count != documentRows.count {
            attributionLog.notice(
                "dropped \(documentRows.count - desired.count) attribution rows whose session no longer exists")
        }
        let desiredSessionIDs = Set(desired.map(\.sessionID))
        let adopted = current.filter { !desiredSessionIDs.contains($0.sessionID) }
        let expected = desired + adopted
        for attribution in desired {
            if attribution.originDeviceID == nil {
                try await database.deleteHydrangeaSessionAttribution(
                    sessionID: attribution.sessionID)
            } else {
                try await database.upsertHydrangeaSessionAttribution(attribution)
            }
        }
        try await attributionBeforeReadBack?()
        let expectedBytes = try canonicalAttributions(expected)
        guard try canonicalAttributions(try await database.hydrangeaSessionAttributions())
            == expectedBytes
        else {
            // A session in the snapshot can be deleted before the read-back: its row is gone, so
            // the read-back lacks it and no write could have put it back. Re-read the sessions
            // and forgive exactly those rows; any other difference is still a mismatch.
            let fresh = try await database.hydrangeaSessionAttributions()
            let freshSessionIDs = Set(fresh.map(\.sessionID))
            let surviving = expected.filter { freshSessionIDs.contains($0.sessionID) }
            guard surviving.count != expected.count,
                try canonicalAttributions(fresh) == canonicalAttributions(surviving)
            else {
                throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.sessionAttribution)
            }
            attributionLog.notice(
                "attribution read-back: \(expected.count - surviving.count) sessions were deleted during reconciliation; treated as deleted")
            return
        }
    }

    private func replaceSessionMirrors(_ document: Data?) throws {
        guard let document else {
            try verifyingDefaults.removeObject(forKey: HydrangeaSessionMirrorStore.defaultsKey)
            guard try canonicalSessionMirrorsFromDefaults() == nil else {
                throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.sessionMirror)
            }
            return
        }
        let rows: [HydrangeaSessionMirror] = try decode(document, source: .sessionMirror)
        try requireUnique(rows, source: .sessionMirror, key: \HydrangeaSessionMirror.sessionID)
        let expected = try canonicalSessionMirrors(rows)
        try verifyingDefaults.set(expected, forKey: HydrangeaSessionMirrorStore.defaultsKey)
        guard try canonicalSessionMirrorsFromDefaults() == expected else {
            throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.sessionMirror)
        }
    }

    private func replaceSettings(_ document: Data?) throws {
        let desired = try document.map {
            try decode($0, as: HydrangeaLegacySettingsDocument.self, source: .settings)
        } ?? HydrangeaLegacySettingsDocument(
            storageMode: nil, diskCapGiB: nil, snapshotSeconds: nil,
            relayAllowed: nil, paranoidMode: nil)
        try settingsReader.replace(with: desired)
        guard try canonical(settingsReader.read()) == canonical(desired) else {
            throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.settings)
        }
    }

    private func replaceCredentialTombstones(_ document: Data?) throws {
        guard let document else {
            try verifyingDefaults.removeObject(forKey: CredentialTombstoneStore.defaultsKey)
            guard try canonicalCredentialTombstonesFromDefaults() == nil else {
                throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(
                    .credentialTombstones)
            }
            return
        }
        let rows: [CredentialTombstone] = try decode(document, source: .credentialTombstones)
        try requireUnique(rows, source: .credentialTombstones, key: \CredentialTombstone.kind)
        let expected = try canonicalCredentialTombstones(rows)
        try verifyingDefaults.set(expected, forKey: CredentialTombstoneStore.defaultsKey)
        guard try canonicalCredentialTombstonesFromDefaults() == expected else {
            throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(
                .credentialTombstones)
        }
    }

    private func replacePairedDevices(_ document: Data?) throws {
        guard let document else {
            do {
                try FileManager.default.removeItem(at: pairedDevicesURL)
            } catch {
                let cocoa = error as NSError
                guard cocoa.domain == NSCocoaErrorDomain,
                    cocoa.code == CocoaError.fileNoSuchFile.rawValue
                else { throw error }
            }
            guard !FileManager.default.fileExists(atPath: pairedDevicesURL.path) else {
                throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.pairedDevices)
            }
            return
        }
        let canonicalDocument = try canonicalPairedDevices(document, source: .pairedDevices)
        try FileManager.default.createDirectory(
            at: pairedDevicesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try canonicalDocument.write(to: pairedDevicesURL, options: .atomic)
        guard try canonicalPairedDevicesFromDisk() == canonicalDocument else {
            throw HydrangeaLegacyPersistenceAdapterError.readBackMismatch(.pairedDevices)
        }
    }

    private func canonicalSessionMirrorsFromDefaults() throws -> Data? {
        guard let data = try verifyingDefaults.data(forKey: HydrangeaSessionMirrorStore.defaultsKey)
        else { return nil }
        let rows: [HydrangeaSessionMirror] = try decode(data, source: .sessionMirror)
        try requireUnique(rows, source: .sessionMirror, key: \HydrangeaSessionMirror.sessionID)
        guard sessionMirrorStore.all().count == rows.count else {
            throw HydrangeaLegacyPersistenceAdapterError.invalidDocument(
                .sessionMirror, "store decode disagreed with strict decode")
        }
        return try canonicalSessionMirrors(rows)
    }

    private func canonicalCredentialTombstonesFromDefaults() throws -> Data? {
        guard let data = try verifyingDefaults.data(forKey: CredentialTombstoneStore.defaultsKey)
        else { return nil }
        let rows: [CredentialTombstone] = try decode(data, source: .credentialTombstones)
        try requireUnique(rows, source: .credentialTombstones, key: \CredentialTombstone.kind)
        guard credentialTombstoneStore.all().count == rows.count else {
            throw HydrangeaLegacyPersistenceAdapterError.invalidDocument(
                .credentialTombstones, "store decode disagreed with strict decode")
        }
        return try canonicalCredentialTombstones(rows)
    }

    private func canonicalPairedDevicesFromDisk() throws -> Data? {
        do {
            return try canonicalPairedDevices(
                Data(contentsOf: pairedDevicesURL), source: .pairedDevices)
        } catch {
            let cocoa = error as NSError
            if cocoa.domain == NSCocoaErrorDomain,
                cocoa.code == CocoaError.fileReadNoSuchFile.rawValue
            {
                return nil
            }
            throw error
        }
    }

    private func canonicalPairedDevices(
        _ data: Data, source: HydrangeaPersistenceSourceID
    ) throws -> Data {
        let envelope: PairedDeviceEnvelope
        do {
            envelope = try JSONDecoder().decode(PairedDeviceEnvelope.self, from: data)
        } catch {
            do {
                envelope = PairedDeviceEnvelope(
                    devices: try JSONDecoder().decode([PairedDevice].self, from: data),
                    tombstones: [])
            } catch {
                throw HydrangeaLegacyPersistenceAdapterError.invalidDocument(
                    source, String(describing: error))
            }
        }
        try requireUnique(envelope.devices, source: source, key: \PairedDevice.deviceID)
        try requireUnique(envelope.tombstones, source: source, key: \MeshTombstone.deviceID)
        return try canonical(PairedDeviceEnvelope(
            devices: envelope.devices.sorted { $0.deviceID < $1.deviceID },
            tombstones: envelope.tombstones.sorted { $0.deviceID < $1.deviceID }))
    }

    private func canonicalMeshDispatches(_ rows: [MeshDispatchRecord]) throws -> Data {
        try canonical(rows.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        })
    }

    private func canonicalAttributions(
        _ rows: [HydrangeaLegacySessionAttribution]
    ) throws -> Data {
        try canonical(rows.sorted { $0.sessionID < $1.sessionID })
    }

    private func canonicalSessionMirrors(_ rows: [HydrangeaSessionMirror]) throws -> Data {
        try canonical(rows.sorted { $0.sessionID.rawValue < $1.sessionID.rawValue })
    }

    private func canonicalCredentialTombstones(_ rows: [CredentialTombstone]) throws -> Data {
        try canonical(rows.sorted { $0.kind.rawValue < $1.kind.rawValue })
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(
        _ data: Data, as type: T.Type = T.self, source: HydrangeaPersistenceSourceID
    ) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw HydrangeaLegacyPersistenceAdapterError.invalidDocument(
                source, String(describing: error))
        }
    }

    private func requireUnique<Element, Key: Hashable>(
        _ values: [Element], source: HydrangeaPersistenceSourceID,
        key: KeyPath<Element, Key>
    ) throws {
        var seen: Set<Key> = []
        for value in values {
            let identifier = value[keyPath: key]
            guard seen.insert(identifier).inserted else {
                throw HydrangeaLegacyPersistenceAdapterError.duplicateRecord(
                    source, String(describing: identifier))
            }
        }
    }
}
