import Foundation
#if canImport(HydrangeaProtocol)
import HydrangeaContinuity
import HydrangeaMesh
import HydrangeaProtocol
#endif

private enum HydrangeaPersistenceResourceError: Error {
    case unavailable(String)
    case verification(String)
}

private struct HydrangeaPersistedSettingsDocument: Codable, Sendable, Equatable {
    let values: HydrangeaLegacySettingsDocument
    let revision: UInt64
}

private actor HydrangeaPersistenceServingLatch {
    private var enabled = false

    func enable() { enabled = true }
    func disable() { enabled = false }
    func isEnabled() -> Bool { enabled }
}

/// Owns all Phase-7 import media. Secrets never enter the document port or a journal; marker
/// writes contain only presence-aware digests, counts, byte counts, and timestamps.
fileprivate actor HydrangeaPersistenceImportResources {
    nonisolated let legacySecretStore: any VerifiedSecretStore
    nonisolated let nodeSecretStore: any VerifiedSecretStore
    nonisolated let identityServingStore: StartupGatedVerifiedSecretStore
    nonisolated let relayServingStore: StartupGatedVerifiedSecretStore
    nonisolated let nodePairedDevicesURL: URL
    nonisolated let legacyPairedDevicesURL: URL

    private let markers: HydrangeaImportMarkerStore
    private let rollbackJournal: FileHydrangeaDocumentStore<HydrangeaRollbackJournal>
    private let sessionAttributionStore:
        FileHydrangeaDocumentStore<[HydrangeaLegacySessionAttribution]>
    private let sessionMirrorStore: FileHydrangeaDocumentStore<[HydrangeaSessionMirror]>
    private let settingsStore: FileHydrangeaDocumentStore<HydrangeaPersistedSettingsDocument>
    private let credentialTombstoneStore: FileHydrangeaDocumentStore<[CredentialTombstone]>
    private let identityGenerator: @Sendable () -> DeviceIdentity
    private let now: @Sendable () -> Date
    private let pairedServing = HydrangeaPersistenceServingLatch()
    private let documentServing: [
        HydrangeaPersistenceSourceID: HydrangeaPersistenceServingLatch
    ]

    init(
        legacySecretStore: any VerifiedSecretStore,
        nodeSecretStore: any VerifiedSecretStore,
        nodePairedDevicesURL: URL,
        legacyPairedDevicesURL: URL,
        persistencePaths: HydrangeaPersistencePaths,
        markers: HydrangeaImportMarkerStore,
        rollbackJournalURL: URL,
        identityGenerator: @escaping @Sendable () -> DeviceIdentity,
        now: @escaping @Sendable () -> Date
    ) {
        self.legacySecretStore = legacySecretStore
        self.nodeSecretStore = nodeSecretStore
        let dualWrite = DualWriteVerifiedSecretStore(
            legacy: legacySecretStore, node: nodeSecretStore)
        self.identityServingStore = StartupGatedVerifiedSecretStore(store: dualWrite)
        self.relayServingStore = StartupGatedVerifiedSecretStore(store: dualWrite)
        self.nodePairedDevicesURL = nodePairedDevicesURL
        self.legacyPairedDevicesURL = legacyPairedDevicesURL
        self.markers = markers
        self.rollbackJournal = FileHydrangeaDocumentStore(url: rollbackJournalURL)
        self.sessionAttributionStore = FileHydrangeaDocumentStore(
            url: persistencePaths.sessionAttribution)
        self.sessionMirrorStore = FileHydrangeaDocumentStore(
            url: persistencePaths.sessionMirrors)
        self.settingsStore = FileHydrangeaDocumentStore(url: persistencePaths.settings)
        self.credentialTombstoneStore = FileHydrangeaDocumentStore(
            url: persistencePaths.credentialTombstones)
        self.identityGenerator = identityGenerator
        self.now = now
        self.documentServing = Dictionary(uniqueKeysWithValues: [
            HydrangeaPersistenceSourceID.sessionAttribution,
            .sessionMirror,
            .settings,
            .credentialTombstones,
        ].map { ($0, HydrangeaPersistenceServingLatch()) })
    }

    func prepareIdentity() async throws {
        let legacyInitial = try readSecret(
            legacySecretStore, account: HostIdentityStore.account)
        let nodeInitial = try readSecret(nodeSecretStore, account: HostIdentityStore.account)

        switch legacyInitial {
        case .present(let bytes):
            do { _ = try DeviceIdentity(importingRaw: bytes) }
            catch { throw HydrangeaPersistenceResourceError.verification(
                "legacy host identity is not valid key material") }
            if nodeInitial != .present(bytes) {
                try writeAndVerify(
                    bytes, store: nodeSecretStore, account: HostIdentityStore.account)
            }
        case .absent:
            if case .present = nodeInitial {
                try removeAndVerify(nodeSecretStore, account: HostIdentityStore.account)
            }
            guard try readSecret(
                legacySecretStore, account: HostIdentityStore.account) == .absent,
                try readSecret(nodeSecretStore, account: HostIdentityStore.account) == .absent
            else {
                throw HydrangeaPersistenceResourceError.verification(
                    "identity generation requires verified absence in both stores")
            }
            let bytes = identityGenerator().exportRaw()
            try writeAndVerify(
                bytes, store: legacySecretStore, account: HostIdentityStore.account)
            try writeAndVerify(bytes, store: nodeSecretStore, account: HostIdentityStore.account)
        }

        let legacyFinal = try readSecret(
            legacySecretStore, account: HostIdentityStore.account)
        let nodeFinal = try readSecret(nodeSecretStore, account: HostIdentityStore.account)
        guard case .present(let legacyBytes) = legacyFinal,
              nodeFinal == .present(legacyBytes)
        else {
            throw HydrangeaPersistenceResourceError.verification(
                "host identity stores did not read back equal")
        }
        do { _ = try DeviceIdentity(importingRaw: legacyBytes) }
        catch { throw HydrangeaPersistenceResourceError.verification(
            "reconciled host identity is not valid key material") }
        try await writeMarker(
            source: .hostIdentity,
            sourceBytes: legacyBytes,
            destinationBytes: legacyBytes,
            recordCount: 1)
    }

    func prepareRelayCredential() async throws {
        let legacyInitial = try readSecret(
            legacySecretStore, account: RelayCredentialStore.account)
        let nodeInitial = try readSecret(nodeSecretStore, account: RelayCredentialStore.account)

        switch legacyInitial {
        case .present(let bytes):
            guard RelayCredentialStore.isValidEncoding(bytes) else {
                throw HydrangeaPersistenceResourceError.verification(
                    "legacy relay credential has invalid encoding")
            }
            if nodeInitial != .present(bytes) {
                try writeAndVerify(
                    bytes, store: nodeSecretStore, account: RelayCredentialStore.account)
            }
        case .absent:
            if case .present = nodeInitial {
                try removeAndVerify(nodeSecretStore, account: RelayCredentialStore.account)
            }
        }

        let legacyFinal = try readSecret(
            legacySecretStore, account: RelayCredentialStore.account)
        let nodeFinal = try readSecret(nodeSecretStore, account: RelayCredentialStore.account)
        guard legacyFinal == nodeFinal else {
            throw HydrangeaPersistenceResourceError.verification(
                "relay credential stores did not read back equal")
        }
        if case .present(let bytes) = legacyFinal,
           !RelayCredentialStore.isValidEncoding(bytes)
        {
            throw HydrangeaPersistenceResourceError.verification(
                "reconciled relay credential has invalid encoding")
        }
        try await writeMarker(
            source: .relayCredential,
            sourceBytes: legacyFinal.bytes,
            destinationBytes: nodeFinal.bytes,
            recordCount: 1)
    }

    func prepareDocument(
        _ source: HydrangeaPersistenceSourceID,
        legacyPort: any HydrangeaLegacyPersistencePort
    ) async throws {
        try requireDocumentSource(source)
        let pending = try await rollbackJournal.read()?.entries.first { $0.source == source }
        // Recovery must observe the mutable rollback representation before writing either medium.
        let legacyInitial = try canonicalDocument(
            try await legacyPort.readDocument(for: source), source: source)
        let intended: Data?
        if let pending {
            let journaled = try decode(
                HydrangeaJournaledDocument.self,
                from: pending.intendedDocument,
                source: source)
            let pendingDocument = try canonicalDocument(journaled.document, source: source)
            let legacyFingerprint = fingerprint(legacyInitial)
            if legacyFingerprint == pending.legacyFingerprintBeforeWrite {
                intended = legacyInitial
            } else if legacyFingerprint == fingerprint(pendingDocument) {
                intended = pendingDocument
            } else {
                intended = legacyInitial
            }
        } else {
            intended = legacyInitial
        }

        try await writePrimary(intended, for: source)
        let legacyReadBack = try canonicalDocument(
            try await legacyPort.readDocument(for: source), source: source)
        let primaryReadBack = try await readPrimaryDocument(for: source)
        guard legacyReadBack == primaryReadBack else {
            throw HydrangeaPersistenceResourceError.verification(
                "\(source.rawValue) media did not read back equal")
        }
        try await writeMarker(
            source: source,
            sourceBytes: legacyReadBack,
            destinationBytes: primaryReadBack,
            recordCount: try recordCount(of: primaryReadBack, source: source))
        try await clearJournalEntry(source)
    }

    func readDocument(_ source: HydrangeaPersistenceSourceID) async throws -> Data? {
        try requireDocumentSource(source)
        return try await readPrimaryDocument(for: source)
    }

    func replaceDocument(
        _ document: Data?,
        for source: HydrangeaPersistenceSourceID,
        settingsRevision: UInt64? = nil,
        legacyPort: any HydrangeaLegacyPersistencePort
    ) async throws {
        try requireDocumentSource(source)
        let intended = try canonicalDocument(document, source: source)
        let legacyBefore = try canonicalDocument(
            try await legacyPort.readDocument(for: source), source: source)
        let journaled = try canonicalBytes(HydrangeaJournaledDocument(document: intended))
        var entries = try await rollbackJournal.read()?.entries ?? []
        entries.removeAll { $0.source == source }
        entries.append(try HydrangeaRollbackJournalEntry(
            source: source,
            legacyFingerprintBeforeWrite: fingerprint(legacyBefore),
            intendedDocument: journaled,
            createdAt: now()))
        try await rollbackJournal.write(HydrangeaRollbackJournal(entries: entries))

        // The node mutation and replayable intent are durable before the rollback mirror moves.
        try await writePrimary(intended, for: source, settingsRevision: settingsRevision)
        guard try await readPrimaryDocument(for: source) == intended else {
            throw HydrangeaPersistenceResourceError.verification(
                "\(source.rawValue) primary did not read back")
        }
        try await legacyPort.replaceDocument(intended, for: source)
        let legacyReadBack = try canonicalDocument(
            try await legacyPort.readDocument(for: source), source: source)
        // A session can commit while this write is suspended. The legacy adapter adopts only
        // those concurrently-created rows, so converge the node primary to that verified superset.
        let reconciled = source == .sessionAttribution ? legacyReadBack : intended
        if reconciled != intended {
            try await writePrimary(
                reconciled, for: source, settingsRevision: settingsRevision)
        }
        guard legacyReadBack == reconciled,
              try await readPrimaryDocument(for: source) == reconciled
        else {
            throw HydrangeaPersistenceResourceError.verification(
                "\(source.rawValue) rollback mirror did not read back")
        }
        try await writeMarker(
            source: source,
            sourceBytes: legacyReadBack,
            destinationBytes: reconciled,
            recordCount: try recordCount(of: reconciled, source: source))
        try await clearJournalEntry(source)
    }

    func settingsSnapshot() async throws -> HydrangeaSettingsSnapshot {
        if let persisted = try await settingsStore.read() {
            return try persisted.values.resolvedSnapshot(revision: persisted.revision)
        }
        return .defaults
    }

    private func requireDocumentSource(_ source: HydrangeaPersistenceSourceID) throws {
        guard Self.documentSources.contains(source) else {
            if source.isSecret {
                throw HydrangeaPersistenceError.secretJournalForbidden(source)
            }
            throw HydrangeaPersistenceResourceError.verification(
                "unsupported document source \(source.rawValue)")
        }
    }

    private static let documentSources: Set<HydrangeaPersistenceSourceID> = [
        .sessionAttribution, .sessionMirror, .settings, .credentialTombstones,
    ]

    private func readPrimaryDocument(
        for source: HydrangeaPersistenceSourceID
    ) async throws -> Data? {
        switch source {
        case .sessionAttribution:
            return try await sessionAttributionStore.read().map(canonicalAttributions)
        case .sessionMirror:
            return try await sessionMirrorStore.read().map(canonicalMirrors)
        case .settings:
            return try await settingsStore.read().map { try canonicalBytes($0.values) }
        case .credentialTombstones:
            return try await credentialTombstoneStore.read().map(canonicalTombstones)
        default:
            try requireDocumentSource(source)
            return nil
        }
    }

    private func writePrimary(
        _ document: Data?,
        for source: HydrangeaPersistenceSourceID,
        settingsRevision: UInt64? = nil
    ) async throws {
        switch source {
        case .sessionAttribution:
            if let document {
                try await sessionAttributionStore.write(try decodeAttributions(document))
            } else {
                try await sessionAttributionStore.remove()
            }
        case .sessionMirror:
            if let document {
                try await sessionMirrorStore.write(try decodeMirrors(document))
            } else {
                try await sessionMirrorStore.remove()
            }
        case .settings:
            guard let document else {
                try await settingsStore.remove()
                return
            }
            let values = try decode(
                HydrangeaLegacySettingsDocument.self, from: document, source: source)
            let existing = try await settingsStore.read()
            let revision: UInt64
            if let settingsRevision {
                revision = settingsRevision
            } else if let existing,
                      try canonicalBytes(existing.values) != document {
                guard existing.revision < UInt64.max else {
                    throw HydrangeaSettingsValidationError.revisionOverflow
                }
                revision = existing.revision + 1
            } else {
                revision = existing?.revision ?? 0
            }
            try await settingsStore.write(HydrangeaPersistedSettingsDocument(
                values: values, revision: revision))
        case .credentialTombstones:
            if let document {
                try await credentialTombstoneStore.write(try decodeTombstones(document))
            } else {
                try await credentialTombstoneStore.remove()
            }
        default:
            try requireDocumentSource(source)
        }
    }

    private func canonicalDocument(
        _ document: Data?, source: HydrangeaPersistenceSourceID
    ) throws -> Data? {
        guard let document else { return nil }
        switch source {
        case .sessionAttribution:
            return try canonicalAttributions(decodeAttributions(document))
        case .sessionMirror:
            return try canonicalMirrors(decodeMirrors(document))
        case .settings:
            return try canonicalBytes(decode(
                HydrangeaLegacySettingsDocument.self, from: document, source: source))
        case .credentialTombstones:
            return try canonicalTombstones(decodeTombstones(document))
        default:
            try requireDocumentSource(source)
            return nil
        }
    }

    private func decodeAttributions(_ data: Data) throws
        -> [HydrangeaLegacySessionAttribution]
    {
        let rows = try decode(
            [HydrangeaLegacySessionAttribution].self,
            from: data,
            source: .sessionAttribution)
        try requireUnique(rows.map(\.sessionID), source: .sessionAttribution)
        return rows.sorted { $0.sessionID < $1.sessionID }
    }

    private func decodeMirrors(_ data: Data) throws -> [HydrangeaSessionMirror] {
        let rows = try decode(
            [HydrangeaSessionMirror].self, from: data, source: .sessionMirror)
        try requireUnique(rows.map { $0.sessionID.rawValue }, source: .sessionMirror)
        return rows.sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
    }

    private func decodeTombstones(_ data: Data) throws -> [CredentialTombstone] {
        let rows = try decode(
            [CredentialTombstone].self, from: data, source: .credentialTombstones)
        try requireUnique(rows.map { $0.kind.rawValue }, source: .credentialTombstones)
        return rows.sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    private func canonicalAttributions(
        _ rows: [HydrangeaLegacySessionAttribution]
    ) throws -> Data {
        try canonicalBytes(rows.sorted { $0.sessionID < $1.sessionID })
    }

    private func canonicalMirrors(_ rows: [HydrangeaSessionMirror]) throws -> Data {
        try canonicalBytes(rows.sorted { $0.sessionID.rawValue < $1.sessionID.rawValue })
    }

    private func canonicalTombstones(_ rows: [CredentialTombstone]) throws -> Data {
        try canonicalBytes(rows.sorted { $0.kind.rawValue < $1.kind.rawValue })
    }

    private func recordCount(
        of document: Data?, source: HydrangeaPersistenceSourceID
    ) throws -> Int {
        guard let document else { return 0 }
        switch source {
        case .sessionAttribution: return try decodeAttributions(document).count
        case .sessionMirror: return try decodeMirrors(document).count
        case .settings: return 5
        case .credentialTombstones: return try decodeTombstones(document).count
        default: return 0
        }
    }

    private func canonicalBytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(
        _ type: T.Type, from data: Data, source: HydrangeaPersistenceSourceID
    ) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw HydrangeaPersistenceResourceError.verification(
                "invalid \(source.rawValue) document: \(error)")
        }
    }

    private func requireUnique<T: Hashable>(
        _ values: [T], source: HydrangeaPersistenceSourceID
    ) throws {
        guard Set(values).count == values.count else {
            throw HydrangeaPersistenceResourceError.verification(
                "duplicate record in \(source.rawValue)")
        }
    }

    func preparePairedDevices(
        legacyPort: any HydrangeaLegacyPersistencePort
    ) async throws {
        let pending = try await rollbackJournal.read()?.entries.first {
            $0.source == .pairedDevices
        }
        let legacyInitial = try await legacyPort.readDocument(for: .pairedDevices)
        let legacyDocument = try legacyInitial.map(FilePairedDeviceStore.decodeDocument)
        let canonicalLegacy = try legacyDocument.map(FilePairedDeviceStore.canonicalBytes)
        let intended: FilePairedDeviceDocument?
        if let pending {
            let pendingDocument = try FilePairedDeviceStore.decodeDocument(
                pending.intendedDocument)
            let pendingBytes = try FilePairedDeviceStore.canonicalBytes(pendingDocument)
            let legacyFingerprint = fingerprint(canonicalLegacy)
            if legacyFingerprint == pending.legacyFingerprintBeforeWrite {
                intended = legacyDocument
            } else if legacyFingerprint == fingerprint(pendingBytes) {
                intended = pendingDocument
            } else {
                intended = legacyDocument
            }
        } else {
            intended = legacyDocument
        }
        if let intended {
            try FilePairedDeviceStore.writeDocument(
                intended, to: nodePairedDevicesURL)
        } else {
            try FilePairedDeviceStore.removeDocument(at: nodePairedDevicesURL)
        }

        let legacyReadBack = try await legacyPort.readDocument(for: .pairedDevices)
        let nodeReadBack = try FilePairedDeviceStore.readDocument(from: nodePairedDevicesURL)
        let canonicalLegacyReadBack = try legacyReadBack.map {
            try FilePairedDeviceStore.canonicalBytes(
                FilePairedDeviceStore.decodeDocument($0))
        }
        let canonicalNode = try nodeReadBack.map(FilePairedDeviceStore.canonicalBytes)
        guard canonicalLegacyReadBack == canonicalNode else {
            throw HydrangeaPersistenceResourceError.verification(
                "paired-device media did not read back equal")
        }
        try await writeMarker(
            source: .pairedDevices,
            sourceBytes: canonicalLegacyReadBack,
            destinationBytes: canonicalNode,
            recordCount: (intended?.devices.count ?? 0) + (intended?.tombstones.count ?? 0))
        try await clearJournalEntry(.pairedDevices)
    }

    func stagePairedDevicesMutation(_ document: FilePairedDeviceDocument) async throws {
        let legacy = try FilePairedDeviceStore.readDocument(from: legacyPairedDevicesURL)
        let legacyBytes = try legacy.map(FilePairedDeviceStore.canonicalBytes)
        let intended = try FilePairedDeviceStore.canonicalBytes(document)
        var entries = try await rollbackJournal.read()?.entries ?? []
        entries.removeAll { $0.source == .pairedDevices }
        entries.append(try HydrangeaRollbackJournalEntry(
            source: .pairedDevices,
            legacyFingerprintBeforeWrite: fingerprint(legacyBytes),
            intendedDocument: intended,
            createdAt: now()))
        try await rollbackJournal.write(HydrangeaRollbackJournal(entries: entries))
    }

    func pairedDevicesMutationVerified(_ document: FilePairedDeviceDocument) async throws {
        let legacy = try FilePairedDeviceStore.readDocument(from: legacyPairedDevicesURL)
        let node = try FilePairedDeviceStore.readDocument(from: nodePairedDevicesURL)
        guard legacy == document, node == document else {
            throw HydrangeaPersistenceResourceError.verification(
                "paired-device dual write did not verify from raw media")
        }
        let bytes = try FilePairedDeviceStore.canonicalBytes(document)
        try await writeMarker(
            source: .pairedDevices,
            sourceBytes: bytes,
            destinationBytes: bytes,
            recordCount: document.devices.count + document.tombstones.count)
        try await clearJournalEntry(.pairedDevices)
    }

    func resetIdentityAndPairings(
        legacyPort: any HydrangeaLegacyPersistencePort
    ) async throws {
        try removeAndVerify(legacySecretStore, account: HostIdentityStore.account)
        try removeAndVerify(nodeSecretStore, account: HostIdentityStore.account)
        try removeAndVerify(legacySecretStore, account: RelayCredentialStore.account)
        try removeAndVerify(nodeSecretStore, account: RelayCredentialStore.account)
        try removeAndVerify(legacySecretStore, account: RelayRoomCredentialStore.account)
        try removeAndVerify(nodeSecretStore, account: RelayRoomCredentialStore.account)
        try await legacyPort.replaceDocument(nil, for: .pairedDevices)
        guard try await legacyPort.readDocument(for: .pairedDevices) == nil else {
            throw HydrangeaPersistenceResourceError.verification(
                "legacy pairing reset did not verify")
        }
        try FilePairedDeviceStore.removeDocument(at: nodePairedDevicesURL)
        try await clearJournalEntry(.pairedDevices)
        try await markers.remove(sourceIDs: [
            HydrangeaPersistenceSourceID.hostIdentity.rawValue,
            HydrangeaPersistenceSourceID.pairedDevices.rawValue,
            HydrangeaPersistenceSourceID.relayCredential.rawValue,
        ])
        identityServingStore.disableServing()
        relayServingStore.disableServing()
        await pairedServing.disable()
    }

    func enableServing(_ source: HydrangeaPersistenceSourceID) async {
        switch source {
        case .hostIdentity:
            identityServingStore.enableServing()
        case .relayCredential:
            relayServingStore.enableServing()
        case .pairedDevices:
            await pairedServing.enable()
        default:
            await documentServing[source]?.enable()
        }
    }

    func disableServing(_ source: HydrangeaPersistenceSourceID) async {
        switch source {
        case .hostIdentity:
            identityServingStore.disableServing()
        case .relayCredential:
            relayServingStore.disableServing()
        case .pairedDevices:
            await pairedServing.disable()
        default:
            await documentServing[source]?.disable()
        }
    }

    func isServingEnabled(_ source: HydrangeaPersistenceSourceID) async -> Bool {
        switch source {
        case .hostIdentity:
            return identityServingStore.isServingEnabled()
        case .relayCredential:
            return relayServingStore.isServingEnabled()
        case .pairedDevices:
            return await pairedServing.isEnabled()
        default:
            return await documentServing[source]?.isEnabled() ?? false
        }
    }

    nonisolated func installFailureHandler(
        for source: HydrangeaPersistenceSourceID,
        _ handler: @escaping @Sendable (SecretStoreFailure) -> Void
    ) {
        switch source {
        case .hostIdentity:
            identityServingStore.setFailureHandler(handler)
        case .relayCredential:
            relayServingStore.setFailureHandler(handler)
        default:
            break
        }
    }

    private enum SecretMaterial: Equatable {
        case present(Data)
        case absent

        var bytes: Data? {
            if case .present(let bytes) = self { return bytes }
            return nil
        }
    }

    private func readSecret(
        _ store: any VerifiedSecretStore, account: String
    ) throws -> SecretMaterial {
        switch store.readSecret(service: nil, account: account) {
        case .present(let data):
            return .present(data)
        case .absent:
            return .absent
        case .failure(let failure):
            throw HydrangeaPersistenceResourceError.unavailable(failure.message)
        }
    }

    private func writeAndVerify(
        _ data: Data, store: any VerifiedSecretStore, account: String
    ) throws {
        guard store.writeSecret(service: nil, account: account, data: data) == .success,
              try readSecret(store, account: account) == .present(data)
        else {
            throw HydrangeaPersistenceResourceError.verification(
                "secret write did not verify")
        }
    }

    private func removeAndVerify(
        _ store: any VerifiedSecretStore, account: String
    ) throws {
        guard store.removeSecret(service: nil, account: account) == .success,
              try readSecret(store, account: account) == .absent
        else {
            throw HydrangeaPersistenceResourceError.verification(
                "secret removal did not verify")
        }
    }

    private func writeMarker(
        source: HydrangeaPersistenceSourceID,
        sourceBytes: Data?,
        destinationBytes: Data?,
        recordCount: Int
    ) async throws {
        try await markers.write(HydrangeaImportMarker(
            source: source.rawValue,
            fingerprint: fingerprint(sourceBytes),
            recordCount: recordCount,
            completedAt: now(),
            destinationFingerprint: fingerprint(destinationBytes),
            byteCount: destinationBytes?.count ?? 0))
    }

    private func clearJournalEntry(
        _ source: HydrangeaPersistenceSourceID
    ) async throws {
        guard var journal = try await rollbackJournal.read() else { return }
        journal.entries.removeAll { $0.source == source }
        if journal.entries.isEmpty {
            try await rollbackJournal.remove()
        } else {
            try await rollbackJournal.write(HydrangeaRollbackJournal(entries: journal.entries))
        }
    }

    private func fingerprint(_ bytes: Data?) -> String {
        var material = Data([bytes == nil ? 0 : 1])
        if let bytes { material.append(bytes) }
        return DeviceIdentity.hostID(ofStaticKey: material)
    }
}

public struct HydrangeaPersistencePreparation: Sendable {
    public let prepare: @Sendable () async -> Bool

    public init(prepare: @escaping @Sendable () async -> Bool) {
        self.prepare = prepare
    }
}

public struct HydrangeaPersistenceServingControl: Sendable {
    public let enable: @Sendable () async -> Void
    public let disable: @Sendable () async -> Void
    public let isEnabled: @Sendable () async -> Bool

    public init(
        enable: @escaping @Sendable () async -> Void,
        disable: @escaping @Sendable () async -> Void,
        isEnabled: @escaping @Sendable () async -> Bool
    ) {
        self.enable = enable
        self.disable = disable
        self.isEnabled = isEnabled
    }
}

/// One construction ledger for startup preparation. The wrapper and factory are both required so
/// an app adapter can only be created from the coordinator-supplied verifying defaults instance.
public struct HydrangeaPersistenceRuntime: Sendable {
    public typealias LegacyPortFactory = @Sendable (HydrangeaVerifyingUserDefaults) ->
        any HydrangeaLegacyPersistencePort

    public let verifyingDefaults: HydrangeaVerifyingUserDefaults
    public let legacyPortFactory: LegacyPortFactory
    public let preparations: [HydrangeaPersistenceSourceID: HydrangeaPersistencePreparation]
    public let servingGates: [HydrangeaPersistenceSourceID: HydrangeaPersistenceServingControl]
    fileprivate let importResources: HydrangeaPersistenceImportResources?

    public init(
        verifyingDefaults: HydrangeaVerifyingUserDefaults,
        legacyPortFactory: @escaping LegacyPortFactory,
        dispatchPreparation: HydrangeaPersistencePreparation,
        dispatchServingGate: HydrangeaPersistenceServingControl
    ) {
        self.init(
            verifyingDefaults: verifyingDefaults,
            legacyPortFactory: legacyPortFactory,
            preparations: [.meshDispatch: dispatchPreparation],
            servingGates: [.meshDispatch: dispatchServingGate],
            importResources: nil)
    }

    public init(
        verifyingDefaults: HydrangeaVerifyingUserDefaults,
        legacyPortFactory: @escaping LegacyPortFactory,
        legacySecretStore: any VerifiedSecretStore,
        nodeSecretStore: any VerifiedSecretStore,
        persistencePaths: HydrangeaPersistencePaths,
        legacyPairedDevicesURL: URL,
        importMarkers: HydrangeaImportMarkerStore,
        identityGenerator: @escaping @Sendable () -> DeviceIdentity = { DeviceIdentity() },
        now: @escaping @Sendable () -> Date = Date.init,
        dispatchPreparation: HydrangeaPersistencePreparation,
        dispatchServingGate: HydrangeaPersistenceServingControl
    ) {
        self.init(
            verifyingDefaults: verifyingDefaults,
            legacyPortFactory: legacyPortFactory,
            preparations: [.meshDispatch: dispatchPreparation],
            servingGates: [.meshDispatch: dispatchServingGate],
            importResources: HydrangeaPersistenceImportResources(
                legacySecretStore: legacySecretStore,
                nodeSecretStore: nodeSecretStore,
                nodePairedDevicesURL: persistencePaths.pairedDevices,
                legacyPairedDevicesURL: legacyPairedDevicesURL,
                persistencePaths: persistencePaths,
                markers: importMarkers,
                rollbackJournalURL: persistencePaths.rollbackJournal,
                identityGenerator: identityGenerator,
                now: now))
    }

    fileprivate init(
        verifyingDefaults: HydrangeaVerifyingUserDefaults,
        legacyPortFactory: @escaping LegacyPortFactory,
        preparations: [HydrangeaPersistenceSourceID: HydrangeaPersistencePreparation],
        servingGates: [HydrangeaPersistenceSourceID: HydrangeaPersistenceServingControl],
        importResources: HydrangeaPersistenceImportResources? = nil
    ) {
        precondition(
            Set(preparations.keys) == Set(servingGates.keys),
            "each persistence preparation requires one serving gate")
        self.verifyingDefaults = verifyingDefaults
        self.legacyPortFactory = legacyPortFactory
        self.preparations = preparations
        self.servingGates = servingGates
        self.importResources = importResources
    }

    /// Standalone construction uses the frozen Application Support paths, defaults domain, and
    /// platform secret medium. All eight persistence gates are active at this boundary.
    public static var live: HydrangeaPersistenceRuntime {
        let domainName = Bundle.main.bundleIdentifier ?? "org.hydrangea.node"
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: HydrangeaStoreLocation
                .resolve(applicationSupport: applicationSupport).root)
        let markers = HydrangeaImportMarkerStore(url: paths.importMarkers)
        let legacyPairedDevicesURL = applicationSupport.appendingPathComponent(
            "paired-devices.json")
        return HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: .standard, domainName: domainName),
            legacyPortFactory: { verifyingDefaults in
                HydrangeaStandaloneLegacyPersistencePort(
                    pairedDevicesURL: legacyPairedDevicesURL,
                    verifyingDefaults: verifyingDefaults)
            },
            legacySecretStore: SecretStores.default,
            nodeSecretStore: SecretStores.default,
            persistencePaths: paths,
            legacyPairedDevicesURL: legacyPairedDevicesURL,
            importMarkers: markers,
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { true }))
    }

    public var identitySecretStore: any VerifiedSecretStore {
        guard let importResources else {
            preconditionFailure("identity persistence resources are required")
        }
        return importResources.identityServingStore
    }

    public var relaySecretStore: any VerifiedSecretStore {
        guard let importResources else {
            preconditionFailure("relay persistence resources are required")
        }
        return importResources.relayServingStore
    }

    public var pairedDevicesURL: URL? {
        importResources?.nodePairedDevicesURL
    }
}

private struct HydrangeaUnavailableLegacyPersistencePort: HydrangeaLegacyPersistencePort {
    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        throw HydrangeaPersistenceError.notPrepared([source])
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        throw HydrangeaPersistenceError.notPrepared([source])
    }
}

private struct HydrangeaStandaloneLegacyPersistencePort: HydrangeaLegacyPersistencePort {
    let pairedDevicesURL: URL
    let verifyingDefaults: HydrangeaVerifyingUserDefaults

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        switch source {
        case .sessionAttribution:
            return try canonical([HydrangeaLegacySessionAttribution]())
        case .sessionMirror:
            return try verifyingDefaults.data(forKey: HydrangeaSessionMirrorStore.defaultsKey)
        case .settings:
            return try canonical(readSettings())
        case .credentialTombstones:
            return try verifyingDefaults.data(forKey: CredentialTombstoneStore.defaultsKey)
        case .pairedDevices:
            return try FilePairedDeviceStore.readDocument(from: pairedDevicesURL).map(
                FilePairedDeviceStore.canonicalBytes)
        default:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        switch source {
        case .sessionAttribution:
            guard document == (try canonical([HydrangeaLegacySessionAttribution]())) else {
                throw HydrangeaPersistenceError.notPrepared([source])
            }
        case .sessionMirror:
            if let document {
                _ = try JSONDecoder().decode([HydrangeaSessionMirror].self, from: document)
                try verifyingDefaults.set(document, forKey: HydrangeaSessionMirrorStore.defaultsKey)
            } else {
                try verifyingDefaults.removeObject(forKey: HydrangeaSessionMirrorStore.defaultsKey)
            }
        case .settings:
            let values = try document.map {
                try JSONDecoder().decode(HydrangeaLegacySettingsDocument.self, from: $0)
            } ?? HydrangeaLegacySettingsDocument(
                storageMode: nil, diskCapGiB: nil, snapshotSeconds: nil,
                relayAllowed: nil, paranoidMode: nil)
            try replaceSettings(values)
        case .credentialTombstones:
            if let document {
                _ = try JSONDecoder().decode([CredentialTombstone].self, from: document)
                try verifyingDefaults.set(document, forKey: CredentialTombstoneStore.defaultsKey)
            } else {
                try verifyingDefaults.removeObject(forKey: CredentialTombstoneStore.defaultsKey)
            }
        case .pairedDevices:
            if let document {
                try FilePairedDeviceStore.writeDocument(
                    FilePairedDeviceStore.decodeDocument(document), to: pairedDevicesURL)
            } else {
                try FilePairedDeviceStore.removeDocument(at: pairedDevicesURL)
            }
        default:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func readSettings() throws -> HydrangeaLegacySettingsDocument {
        let rawStorageMode = try verifyingDefaults.string(
            forKey: HydrangeaNodeSettings.storageModeKey)
        let storageMode: HydrangeaStorageMode?
        if let rawStorageMode {
            guard let value = HydrangeaStorageMode(rawValue: rawStorageMode) else {
                throw HydrangeaVerifyingUserDefaultsError.typeMismatch(
                    key: HydrangeaNodeSettings.storageModeKey,
                    expected: "HydrangeaStorageMode")
            }
            storageMode = value
        } else {
            storageMode = nil
        }
        return try HydrangeaLegacySettingsDocument(
            storageMode: storageMode,
            diskCapGiB: verifyingDefaults.integer(forKey: HydrangeaNodeSettings.diskCapGiBKey),
            snapshotSeconds: verifyingDefaults.integer(
                forKey: HydrangeaNodeSettings.snapshotSecondsKey),
            relayAllowed: verifyingDefaults.boolean(
                forKey: HydrangeaNodeSettings.relayAllowedKey),
            paranoidMode: verifyingDefaults.boolean(
                forKey: HydrangeaNodeSettings.paranoidModeKey))
    }

    private func replaceSettings(_ document: HydrangeaLegacySettingsDocument) throws {
        try replace(document.storageMode?.rawValue, key: HydrangeaNodeSettings.storageModeKey)
        try replace(document.diskCapGiB, key: HydrangeaNodeSettings.diskCapGiBKey)
        try replace(document.snapshotSeconds, key: HydrangeaNodeSettings.snapshotSecondsKey)
        try replace(document.relayAllowed, key: HydrangeaNodeSettings.relayAllowedKey)
        try replace(document.paranoidMode, key: HydrangeaNodeSettings.paranoidModeKey)
    }

    private func replace(_ value: String?, key: String) throws {
        if let value { try verifyingDefaults.set(value, forKey: key) }
        else { try verifyingDefaults.removeObject(forKey: key) }
    }

    private func replace(_ value: Int?, key: String) throws {
        if let value { try verifyingDefaults.set(value, forKey: key) }
        else { try verifyingDefaults.removeObject(forKey: key) }
    }

    private func replace(_ value: Bool?, key: String) throws {
        if let value { try verifyingDefaults.set(value, forKey: key) }
        else { try verifyingDefaults.removeObject(forKey: key) }
    }
}

/// Actor-isolated registry and single-flight executor for the Phase-7 source gates.
public actor HydrangeaPersistenceCoordinator {
    private var gates: [HydrangeaPersistenceSourceID: HydrangeaStartupGate]
    private let legacyPort: any HydrangeaLegacyPersistencePort
    private let preparations: [HydrangeaPersistenceSourceID: HydrangeaPersistencePreparation]
    private let servingGates: [HydrangeaPersistenceSourceID: HydrangeaPersistenceServingControl]
    private let importResources: HydrangeaPersistenceImportResources?
    private var preparationTasks: [HydrangeaPersistenceSourceID: Task<Bool, Never>] = [:]
    private var liveFailureHandler: (@Sendable (HydrangeaPersistenceSourceID, String) async -> Void)?
    private let settingsConsumer: @Sendable (HydrangeaSettingsSnapshot) async -> Void
    private let now: @Sendable () -> Date

    init(
        runtime: HydrangeaPersistenceRuntime,
        sources: Set<HydrangeaPersistenceSourceID> = Set(HydrangeaPersistenceSourceID.allCases),
        settingsConsumer: @escaping @Sendable (HydrangeaSettingsSnapshot) async -> Void = { _ in },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.now = now
        self.settingsConsumer = settingsConsumer
        let legacyPort = runtime.legacyPortFactory(runtime.verifyingDefaults)
        self.legacyPort = legacyPort
        self.importResources = runtime.importResources
        var preparations = runtime.preparations
        var servingGates = runtime.servingGates
        if let resources = runtime.importResources {
            preparations[.hostIdentity] = HydrangeaPersistencePreparation {
                do { try await resources.prepareIdentity(); return true }
                catch { return false }
            }
            preparations[.relayCredential] = HydrangeaPersistencePreparation {
                do { try await resources.prepareRelayCredential(); return true }
                catch { return false }
            }
            preparations[.pairedDevices] = HydrangeaPersistencePreparation {
                do { try await resources.preparePairedDevices(legacyPort: legacyPort); return true }
                catch { return false }
            }
            for source in [
                HydrangeaPersistenceSourceID.sessionAttribution,
                .sessionMirror,
                .settings,
                .credentialTombstones,
            ] {
                preparations[source] = HydrangeaPersistencePreparation {
                    do {
                        try await resources.prepareDocument(source, legacyPort: legacyPort)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            for source in [
                HydrangeaPersistenceSourceID.hostIdentity,
                .relayCredential,
                .pairedDevices,
                .sessionAttribution,
                .sessionMirror,
                .settings,
                .credentialTombstones,
            ] {
                servingGates[source] = HydrangeaPersistenceServingControl(
                    enable: { await resources.enableServing(source) },
                    disable: { await resources.disableServing(source) },
                    isEnabled: { await resources.isServingEnabled(source) })
            }
        }
        self.preparations = preparations
        self.servingGates = servingGates
        let instant = now()
        self.gates = Dictionary(uniqueKeysWithValues: sources.map {
            let state: HydrangeaPersistenceGateState =
                preparations[$0] == nil ? .unused : .blocked
            return ($0, HydrangeaStartupGate(source: $0, state: state, changedAt: instant))
        })
    }

    public func status(
        for source: HydrangeaPersistenceSourceID
    ) -> HydrangeaPersistenceGateSnapshot? {
        gates[source]?.snapshot
    }

    public func statuses() -> [HydrangeaPersistenceGateSnapshot] {
        gates.values.map(\.snapshot).sorted { $0.source.rawValue < $1.source.rawValue }
    }

    func setLiveFailureHandler(
        _ handler: @escaping @Sendable (HydrangeaPersistenceSourceID, String) async -> Void
    ) {
        liveFailureHandler = handler
    }

    public func requireVerified(_ sources: HydrangeaPersistenceSourceID...) -> Bool {
        requireVerified(HydrangeaPersistenceRequirement(sources: Set(sources)))
    }

    public func requireVerified(_ requirement: HydrangeaPersistenceRequirement) -> Bool {
        requirement.sources.allSatisfy { gates[$0]?.state == .verified }
    }

    /// Prepares every active requirement exactly once per attempt. `unused` is a deliberately
    /// temporary Stage-7.3/7.4 pass-through; ordinary facade checks still require `verified`.
    public func prepareAndRequireVerified(
        _ requirement: HydrangeaPersistenceRequirement
    ) async -> Bool {
        for source in requirement.sources.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let state = gates[source]?.state else { return false }
            switch state {
            case .unused, .verified:
                continue
            case .blocked, .preparing, .failed:
                guard await prepare(source) else { return false }
            }
        }
        return requirement.sources.allSatisfy {
            guard let state = gates[$0]?.state else { return false }
            return state == .verified || state == .unused
        }
    }

    public func sessionAttributions() async throws
        -> [HydrangeaLegacySessionAttribution]
    {
        try requireVerifiedOrThrow(.sessionAttribution)
        guard let resources = importResources,
              let document = try await resources.readDocument(.sessionAttribution)
        else { return [] }
        return try decode([HydrangeaLegacySessionAttribution].self, from: document)
            .sorted { $0.sessionID < $1.sessionID }
    }

    public func sessionAttribution(
        sessionID: String
    ) async throws -> HydrangeaLegacySessionAttribution? {
        try await sessionAttributions().first { $0.sessionID == sessionID }
    }

    public func setSessionAttribution(
        sessionID: String, originDeviceID: String?
    ) async throws {
        var rows = try await sessionAttributions()
        rows.removeAll { $0.sessionID == sessionID }
        rows.append(HydrangeaLegacySessionAttribution(
            sessionID: sessionID, originDeviceID: originDeviceID))
        try await replaceLiveDocument(
            try canonical(rows.sorted { $0.sessionID < $1.sessionID }),
            source: .sessionAttribution)
    }

    public func removeSessionAttribution(sessionID: String) async throws {
        var rows = try await sessionAttributions()
        rows.removeAll { $0.sessionID == sessionID }
        try await replaceLiveDocument(
            try canonical(rows.sorted { $0.sessionID < $1.sessionID }),
            source: .sessionAttribution)
    }

    public func sessionMirrors() async throws -> [HydrangeaSessionMirror] {
        try requireVerifiedOrThrow(.sessionMirror)
        guard let resources = importResources,
              let document = try await resources.readDocument(.sessionMirror)
        else { return [] }
        return try decode([HydrangeaSessionMirror].self, from: document)
            .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
    }

    public func replaceSessionMirrors(_ mirrors: [HydrangeaSessionMirror]) async throws {
        let sorted = mirrors.sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
        try await replaceLiveDocument(
            sorted.isEmpty ? nil : try canonical(sorted), source: .sessionMirror)
    }

    public func upsertSessionMirror(_ mirror: HydrangeaSessionMirror) async throws {
        var rows = try await sessionMirrors()
        rows.removeAll { $0.sessionID == mirror.sessionID }
        rows.append(mirror)
        try await replaceSessionMirrors(rows)
    }

    public func credentialTombstones() async throws -> [CredentialTombstone] {
        try requireVerifiedOrThrow(.credentialTombstones)
        guard let resources = importResources,
              let document = try await resources.readDocument(.credentialTombstones)
        else { return [] }
        return try decode([CredentialTombstone].self, from: document)
            .sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    @discardableResult
    public func recordCredentialTombstones(
        _ incoming: [CredentialTombstone]
    ) async throws -> [CredentialTombstone] {
        var table = Dictionary(uniqueKeysWithValues:
            try await credentialTombstones().map { ($0.kind, $0) })
        var changed: Set<CredentialKind> = []
        for stone in incoming {
            let winner = CredentialTombstone.merged(table[stone.kind], stone)
            if winner != table[stone.kind] {
                table[stone.kind] = winner
                changed.insert(stone.kind)
            }
        }
        guard !changed.isEmpty else { return [] }
        let sorted = table.values.sorted { $0.kind.rawValue < $1.kind.rawValue }
        try await replaceLiveDocument(try canonical(sorted), source: .credentialTombstones)
        return changed.compactMap { table[$0] }
            .sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    public func settingsSnapshot() async throws -> HydrangeaSettingsSnapshot {
        try requireVerifiedOrThrow(.settings)
        guard let importResources else {
            throw HydrangeaPersistenceError.notPrepared([.settings])
        }
        return try await importResources.settingsSnapshot()
    }

    /// Replays the verified snapshot into a consumer constructed after startup reconciliation
    /// (notably the process-lifetime durability service).
    func synchronizeSettingsConsumer() async throws {
        await settingsConsumer(try await settingsSnapshot())
    }

    public func applySettings(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        let currentSnapshot = try await settingsSnapshot()
        let nextSnapshot = try currentSnapshot.applying(patch)
        guard let importResources else {
            throw HydrangeaPersistenceError.notPrepared([.settings])
        }
        let currentDocument: HydrangeaLegacySettingsDocument
        if let data = try await importResources.readDocument(.settings) {
            currentDocument = try decode(HydrangeaLegacySettingsDocument.self, from: data)
        } else {
            currentDocument = try HydrangeaLegacySettingsDocument(
                storageMode: nil, diskCapGiB: nil, snapshotSeconds: nil,
                relayAllowed: nil, paranoidMode: nil)
        }

        let document = try HydrangeaLegacySettingsDocument(
            storageMode: patch.reset.contains(.storageMode)
                ? nil : (patch.storageMode ?? currentDocument.storageMode),
            diskCapGiB: patch.reset.contains(.diskCapGiB)
                ? nil : (patch.diskCapGiB ?? currentDocument.diskCapGiB),
            snapshotSeconds: patch.reset.contains(.snapshotSeconds)
                ? nil : (patch.snapshotSeconds ?? currentDocument.snapshotSeconds),
            relayAllowed: patch.reset.contains(.relayAllowed)
                ? nil : (patch.relayAllowed ?? currentDocument.relayAllowed),
            paranoidMode: patch.reset.contains(.paranoidMode)
                ? nil : (patch.paranoidMode ?? currentDocument.paranoidMode))
        try await replaceLiveDocument(
            try canonical(document),
            source: .settings,
            settingsRevision: nextSnapshot.revision)
        await settingsConsumer(nextSnapshot)
        return nextSnapshot
    }

    private func replaceLiveDocument(
        _ document: Data?,
        source: HydrangeaPersistenceSourceID,
        settingsRevision: UInt64? = nil
    ) async throws {
        try requireVerifiedOrThrow(source)
        guard let importResources else {
            throw HydrangeaPersistenceError.notPrepared([source])
        }
        do {
            try await importResources.replaceDocument(
                document,
                for: source,
                settingsRevision: settingsRevision,
                legacyPort: legacyPort)
        } catch {
            let failure = HydrangeaPersistenceFailure(
                code: .verificationFailed,
                message: "live \(source.rawValue) mutation did not verify: \(error)")
            if let servingGate = servingGates[source] { await servingGate.disable() }
            transition(source, to: .failed, failure: failure)
            if let liveFailureHandler {
                await liveFailureHandler(source, failure.message)
            }
            throw HydrangeaPersistenceError.sourceFailed(source, failure)
        }
    }

    private func requireVerifiedOrThrow(
        _ source: HydrangeaPersistenceSourceID
    ) throws {
        guard gates[source]?.state == .verified else {
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    func makePairedDeviceStore(
        fallback: @Sendable () -> any PairedDeviceStore
    ) -> any PairedDeviceStore {
        guard let resources = importResources else { return fallback() }
        return FilePairedDeviceStore(
            url: resources.nodePairedDevicesURL,
            rollbackURL: resources.legacyPairedDevicesURL,
            persistenceWillWrite: { document in
                try await resources.stagePairedDevicesMutation(document)
            },
            persistenceDidVerify: { [weak self] document in
                await self?.pairedDevicesMutationVerified(document)
            },
            persistenceDidFail: { [weak self] message in
                await self?.pairedDevicesMutationFailed(message)
            })
    }

    func resetIdentityAndPairings() async throws {
        guard let importResources else {
            throw HydrangeaPersistenceError.notPrepared([.hostIdentity, .pairedDevices])
        }
        do {
            try await importResources.resetIdentityAndPairings(legacyPort: legacyPort)
            transition(.hostIdentity, to: .blocked)
            transition(.pairedDevices, to: .blocked)
        } catch {
            let failure = HydrangeaPersistenceFailure(
                code: .verificationFailed,
                message: "identity and pairing reset did not verify")
            transition(.hostIdentity, to: .failed, failure: failure)
            transition(.pairedDevices, to: .failed, failure: failure)
            throw HydrangeaPersistenceError.sourceFailed(.hostIdentity, failure)
        }
    }

    private func pairedDevicesMutationVerified(
        _ document: FilePairedDeviceDocument
    ) async {
        guard let importResources else { return }
        do {
            try await importResources.pairedDevicesMutationVerified(document)
        } catch {
            await pairedDevicesMutationFailed("paired-device marker verification failed")
        }
    }

    private func pairedDevicesMutationFailed(_ message: String) async {
        if let gate = servingGates[.pairedDevices] { await gate.disable() }
        transition(.pairedDevices, to: .failed, failure: HydrangeaPersistenceFailure(
            code: .verificationFailed, message: message))
        notifyLiveFailure(.pairedDevices, message: message)
    }

    private func secretMutationFailed(
        _ source: HydrangeaPersistenceSourceID, message: String
    ) async {
        transition(source, to: .failed, failure: HydrangeaPersistenceFailure(
            code: .verificationFailed, message: message))
        notifyLiveFailure(source, message: message)
    }

    private func notifyLiveFailure(
        _ source: HydrangeaPersistenceSourceID, message: String
    ) {
        guard let liveFailureHandler else { return }
        Task { await liveFailureHandler(source, message) }
    }

    private func prepare(_ source: HydrangeaPersistenceSourceID) async -> Bool {
        guard let preparation = preparations[source], let servingGate = servingGates[source] else {
            transition(source, to: .failed, failure: HydrangeaPersistenceFailure(
                code: .verificationFailed,
                message: "registered persistence source has no preparation or serving gate"))
            return false
        }

        let task: Task<Bool, Never>
        if let inFlight = preparationTasks[source] {
            task = inFlight
        } else {
            transition(source, to: .preparing)
            let started = Task { await preparation.prepare() }
            preparationTasks[source] = started
            task = started
        }

        let completed = await task.value
        preparationTasks[source] = nil
        if completed {
            importResources?.installFailureHandler(for: source) { [weak self] failure in
                Task {
                    await self?.secretMutationFailed(source, message: failure.message)
                }
            }
            await servingGate.enable()
            transition(source, to: .verified)
            if source == .settings, let resources = importResources,
               let snapshot = try? await resources.settingsSnapshot()
            {
                await settingsConsumer(snapshot)
            }
            return true
        }

        await servingGate.disable()
        transition(source, to: .failed, failure: HydrangeaPersistenceFailure(
            code: .verificationFailed,
            message: "startup persistence preparation did not verify"))
        return false
    }

    func transition(
        _ source: HydrangeaPersistenceSourceID,
        to state: HydrangeaPersistenceGateState,
        failure: HydrangeaPersistenceFailure? = nil
    ) {
        guard var gate = gates[source] else { return }
        gate.transition(to: state, failure: failure, at: now())
        gates[source] = gate
    }
}
