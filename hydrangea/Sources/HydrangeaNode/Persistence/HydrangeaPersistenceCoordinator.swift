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
    private var preparationFlights: [UInt64: PreparationFlight] = [:]
    private var nextPreparationFlightID: UInt64 = 0
    /// The writes of each source's most recent flight. A fresh flight starts writing only once
    /// these have finished, so a stale flight's writes never interleave with a newer one's.
    private var latestPreparationWrites: [HydrangeaPersistenceSourceID: Task<Bool, Never>] = [:]
    /// Bumped by every live failure of a source (and an identity reset), before anything awaits.
    /// A flight started at an older revision may finish its writes but never vouches for the
    /// source: it mutates no gate, and the next caller starts a fresh flight.
    private var preparationRevisions: [HydrangeaPersistenceSourceID: UInt64] = [:]
    /// Moves with every live failure, every identity reset and every gate that stops verifying,
    /// in the same actor turn that records it, and with the node's `revokeServing()`. A serving
    /// permit is current only at the revision it was issued at. Lock-protected rather than
    /// actor state, so the node checks a permit in the very turn it publishes `.running`.
    nonisolated let servingRevision = HydrangeaServingRevision()
    /// The latest decision for each source's serving gate; absent means disabled.
    private var servingWanted: [HydrangeaPersistenceSourceID: Bool] = [:]
    private var liveFailureHandler: (@Sendable (HydrangeaPersistenceSourceID, String) async -> Void)?
    /// Every live failure, and every failed startup preparation, is logged here at error (the
    /// `mesh-lifecycle` category); the node points it at its recovery policy's sink. The node's
    /// recovery re-verification is the one quiet caller: it logs its own throttled summaries.
    private var gateFailureLog: @Sendable (String) -> Void = { writeServerLifecycleLog(.error, $0) }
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

    func setGateFailureLog(_ log: @escaping @Sendable (String) -> Void) {
        gateFailureLog = log
    }

    /// Re-runs preparation and verification for one source after a live failure — the step
    /// `prepareAndRequireVerified` already takes for a failed source on every reconcile, narrowed
    /// to one source for the node's recovery loop. True when the source now verifies (or needs
    /// no preparation). A failed re-verification is not logged here — the loop reports it,
    /// throttled — but a separate live failure that lands meanwhile is.
    func reverifyFailedSource(_ source: HydrangeaPersistenceSourceID) async -> Bool {
        guard let state = gates[source]?.state else { return false }
        switch state {
        case .unused, .verified:
            return true
        case .blocked, .preparing, .failed:
            return await prepare(source, logsFailure: false)
        }
    }

    /// Returns once every preparation that the node's background work started or joined has
    /// finished its whole transaction: writes, serving and the gate's publication. The node's
    /// `stop()` cancels that work first, and cancelled background work starts or joins nothing
    /// (see `prepare`), so no primary-document, marker or journal write of theirs lands later.
    func drainBackgroundPreparations() async {
        let pending = preparationFlights.values.filter(\.background).map(\.transaction)
        for transaction in pending { _ = await transaction.value }
    }

    /// The server's admission, decided in one actor turn: a permit while every server
    /// prerequisite is verified (or unused), nil otherwise. The node commits a generation only
    /// with one.
    func admitServing() -> HydrangeaServingPermit? {
        guard serverPrerequisitesHold else { return nil }
        return servingRevision.permit()
    }

    /// False once a live failure, an identity reset, a gate leaving `.verified` or
    /// `revokeServing()` has happened since the permit was issued. Needs no actor hop.
    nonisolated func permitIsCurrent(_ permit: HydrangeaServingPermit) -> Bool {
        servingRevision.revocation(of: permit) == nil
    }

    /// Nil while `permit` is current; otherwise why the serving revision last moved.
    nonisolated func servingRevocation(
        of permit: HydrangeaServingPermit
    ) -> HydrangeaServingRevocation? {
        servingRevision.revocation(of: permit)
    }

    /// The node's `stop()`, in its first turn: no permit issued before it stays current.
    nonisolated func revokeServing() {
        servingRevision.revoke(.stop)
    }

    private var serverPrerequisitesHold: Bool {
        HydrangeaPersistenceRequirement.serverPrerequisites.sources.allSatisfy {
            guard let state = gates[$0]?.state else { return false }
            return state == .verified || state == .unused
        }
    }

    public func requireVerified(_ sources: HydrangeaPersistenceSourceID...) -> Bool {
        requireVerified(HydrangeaPersistenceRequirement(sources: Set(sources)))
    }

    public func requireVerified(_ requirement: HydrangeaPersistenceRequirement) -> Bool {
        requirement.sources.allSatisfy { gates[$0]?.state == .verified }
    }

    /// Prepares every active requirement exactly once per attempt. `unused` is a deliberately
    /// temporary Stage-7.3/7.4 pass-through; ordinary facade checks still require `verified`.
    /// Background work that has been cancelled stops before its next source (see `prepare`).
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

    /// Record credential deletions; returns the ones that changed the table.
    ///
    /// The embedder's entry point (reachable through the public `HydrangeaNode.persistenceCoordinator`). Credential vault
    /// plan §6.1 (W4): a vault deletion originates only through the node's replicator, never from the embedder, so every
    /// `vault-entry/` kind (a malformed one included) is dropped here first, as `SyncHost.broadcastCredentialRevocation`
    /// drops it before the fan-out.
    @discardableResult
    public func recordCredentialTombstones(
        _ incoming: [CredentialTombstone]
    ) async throws -> [CredentialTombstone] {
        let ordinary = incoming.filter { !$0.kind.isVaultEntry }
        if ordinary.count != incoming.count {
            writeServerLifecycleLog(
                .notice,
                "vault: dropped \(incoming.count - ordinary.count) tombstone(s) from the embedder")
        }
        guard !ordinary.isEmpty else { return [] }
        return try await recordCredentialTombstonesKeepingVaultKinds(ordinary)
    }

    /// `recordCredentialTombstones` without the embedder filter: for the node, whose vault tombstones (the replicator's
    /// own deletions and those it honoured from peers) have been through the replicator's checks before they land here.
    @discardableResult
    package func recordCredentialTombstonesKeepingVaultKinds(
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
            recordLiveFailure(source, failure)
            let handled = notifyLiveFailure(source, message: failure.message)
            await settleServing(source)
            // The caller's write still throws only once the node has handled the failure.
            await handled?.value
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
        // Before the reset's first await: no flight vouches for either source any more and no
        // serving permit outlives the reset.
        invalidate(.hostIdentity, because: "identity and pairing reset")
        invalidate(.pairedDevices, because: "identity and pairing reset")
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

    func pairedDevicesMutationFailed(_ message: String) async {
        await liveMutationFailed(.pairedDevices, message: message)
    }

    /// One live failure of `source`. In one actor turn: permits revoked, the gate failed and the
    /// node notified. Only then is serving disabled, which may await.
    func liveMutationFailed(_ source: HydrangeaPersistenceSourceID, message: String) async {
        recordLiveFailure(source, HydrangeaPersistenceFailure(
            code: .verificationFailed, message: message))
        notifyLiveFailure(source, message: message)
        await settleServing(source)
    }

    /// A secret serving store has already failed closed by itself (`failClosed`).
    private func secretMutationFailed(
        _ source: HydrangeaPersistenceSourceID, message: String
    ) async {
        recordLiveFailure(source, HydrangeaPersistenceFailure(
            code: .verificationFailed, message: message))
        notifyLiveFailure(source, message: message)
    }

    /// The synchronous half of every live failure, in one actor turn: `source` is invalidated
    /// and its gate failed (and logged), so no permit is issued past the failure.
    private func recordLiveFailure(
        _ source: HydrangeaPersistenceSourceID, _ failure: HydrangeaPersistenceFailure
    ) {
        invalidate(source, because: failure.message)
        transition(source, to: .failed, failure: failure)
    }

    /// No flight in flight vouches for `source` any more, its serving gate is to end disabled,
    /// and no permit issued before stays current. Callers run this before anything awaits.
    private func invalidate(_ source: HydrangeaPersistenceSourceID, because message: String) {
        preparationRevisions[source, default: 0] &+= 1
        servingWanted[source] = false
        servingRevision.revoke(.gate(source, message: message))
    }

    /// Starts the node's handler for a live failure. Callers run this in the same actor turn
    /// that records the failure, so the notification never waits behind the serving disable.
    @discardableResult
    private func notifyLiveFailure(
        _ source: HydrangeaPersistenceSourceID, message: String
    ) -> Task<Void, Never>? {
        guard let liveFailureHandler else { return nil }
        return Task { await liveFailureHandler(source, message) }
    }

    /// Prepares `source` through its current flight (one started at the source's current
    /// revision), starting one if there is none. The flight owns the whole transaction; a caller
    /// only awaits its result. Cancelled background work (a recovery or watchdog that the node's
    /// `stop()` or a newer failure retired) starts and joins nothing.
    private func prepare(
        _ source: HydrangeaPersistenceSourceID, logsFailure: Bool = true
    ) async -> Bool {
        guard let preparation = preparations[source], servingGates[source] != nil else {
            transition(source, to: .failed, failure: HydrangeaPersistenceFailure(
                code: .verificationFailed,
                message: "registered persistence source has no preparation or serving gate"),
                logsFailure: logsFailure)
            return false
        }
        let background = HydrangeaBackgroundWork.isActive
        while true {
            if background, Task.isCancelled { return false }
            let revision = preparationRevisions[source, default: 0]
            if let current = preparationFlights.first(where: {
                $0.value.source == source && $0.value.revision == revision
            }) {
                if background { preparationFlights[current.key]?.background = true }
                return await current.value.transaction.value
            }
            // A stale flight is never joined, but its writes finish before a fresh flight writes.
            guard let previous = latestPreparationWrites[source] else { break }
            _ = await previous.value
            if latestPreparationWrites[source] == previous { latestPreparationWrites[source] = nil }
        }
        let revision = preparationRevisions[source, default: 0]
        nextPreparationFlightID &+= 1
        let id = nextPreparationFlightID
        transition(source, to: .preparing)
        let writes = Task { await preparation.prepare() }
        let transaction = Task {
            await self.finishPreparationFlight(
                id, source: source, revision: revision, writes: writes, logsFailure: logsFailure)
        }
        preparationFlights[id] = PreparationFlight(
            source: source, revision: revision, writes: writes, transaction: transaction,
            background: background)
        latestPreparationWrites[source] = writes
        return await transaction.value
    }

    /// The rest of one flight's transaction, run by the flight itself. A flight that a live
    /// failure overtook (its revision moved) mutates no gate and makes no serving decision: the
    /// failure owns the gate, and the next caller starts a fresh flight.
    private func finishPreparationFlight(
        _ id: UInt64,
        source: HydrangeaPersistenceSourceID,
        revision: UInt64,
        writes: Task<Bool, Never>,
        logsFailure: Bool
    ) async -> Bool {
        defer { preparationFlights[id] = nil }
        let completed = await writes.value
        guard preparationRevisions[source, default: 0] == revision else { return false }
        guard completed else {
            transition(source, to: .failed, failure: HydrangeaPersistenceFailure(
                code: .verificationFailed,
                message: "startup persistence preparation did not verify"),
                logsFailure: logsFailure)
            servingWanted[source] = false
            await settleServing(source)
            return false
        }
        importResources?.installFailureHandler(for: source) { [weak self] failure in
            Task {
                await self?.secretMutationFailed(source, message: failure.message)
            }
        }
        servingWanted[source] = true
        await settleServing(source)
        // A live failure that landed while serving was being enabled owns the gate now.
        guard preparationRevisions[source, default: 0] == revision else { return false }
        transition(source, to: .verified)
        if source == .settings, let resources = importResources,
           let snapshot = try? await resources.settingsSnapshot()
        {
            await settingsConsumer(snapshot)
        }
        return true
    }

    /// Moves `source`'s serving gate to the latest decision in `servingWanted` and keeps it
    /// there. Gate operations can complete out of order (an enable that a live failure overtook
    /// can land after the failure's disable), so whoever completes one applies the latest
    /// decision again if it differs from what that operation applied. The gate therefore always
    /// ends at the latest decision: an overtaken enable is undone, and a newer flight's enable is
    /// never disabled.
    private func settleServing(_ source: HydrangeaPersistenceSourceID) async {
        guard let gate = servingGates[source] else { return }
        var applying = servingWanted[source] ?? false
        while true {
            if applying { await gate.enable() } else { await gate.disable() }
            let wanted = servingWanted[source] ?? false
            guard wanted != applying else { return }
            applying = wanted
        }
    }

    /// Every transition to `.failed` is logged unless the caller reports it itself
    /// (`logsFailure: false`, only the recovery's re-verification). A gate that stops verifying
    /// revokes every serving permit in this same turn, however it got there.
    func transition(
        _ source: HydrangeaPersistenceSourceID,
        to state: HydrangeaPersistenceGateState,
        failure: HydrangeaPersistenceFailure? = nil,
        logsFailure: Bool = true
    ) {
        guard var gate = gates[source] else { return }
        let held = gate.state == .verified || gate.state == .unused
        gate.transition(to: state, failure: failure, at: now())
        gates[source] = gate
        if held, state != .verified, state != .unused {
            servingRevision.revoke(.gate(source, message: failure?.message ?? "\(state)"))
        }
        if state == .failed, logsFailure {
            gateFailureLog(
                "persistence gate \(source) failed: \(failure?.message ?? "no failure recorded")")
        }
    }

    /// One preparation transaction. `writes` is `preparation.prepare()`, every write the flight
    /// makes; `transaction` is all of it (writes, serving and the gate's publication) and is what
    /// callers and the drain await.
    private struct PreparationFlight {
        let source: HydrangeaPersistenceSourceID
        /// The source's failure revision when the flight started.
        let revision: UInt64
        let writes: Task<Bool, Never>
        let transaction: Task<Bool, Never>
        /// Started or joined on behalf of the node's background work, so `stop()` drains it.
        var background: Bool
    }
}

/// Issued by `HydrangeaPersistenceCoordinator.admitServing()` while every server prerequisite
/// verifies, and current until the coordinator's serving revision moves.
struct HydrangeaServingPermit: Sendable, Equatable {
    fileprivate let revision: UInt64
}

/// The coordinator's serving revision, readable from any actor without a hop. The coordinator
/// moves it in the actor turn that records a failure, a reset or a gate that stops verifying;
/// the node's `stop()` moves it in its first turn. One lock covers every revocation and every
/// server publication: the node checks the committed generation's permit, stores the snapshot
/// and yields its event inside `withCurrent`, so no revocation lands between that check and the
/// publication, and no `.running` is published after a revocation.
final class HydrangeaServingRevision: @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var latest: HydrangeaServingRevocation?

    func permit() -> HydrangeaServingPermit {
        withCurrent { HydrangeaServingPermit(revision: $0.revision) }
    }

    func revoke(_ cause: HydrangeaServingRevocation) {
        lock.lock(); defer { lock.unlock() }
        revision &+= 1
        latest = cause
    }

    /// Nil while `permit` is current; otherwise why the revision last moved.
    func revocation(of permit: HydrangeaServingPermit) -> HydrangeaServingRevocation? {
        withCurrent { $0.revocation(of: permit) }
    }

    /// Runs `body` under the lock `revoke` takes, so the revision cannot move while it runs:
    /// whatever `body` publishes for a permit it found current is out before any later
    /// revocation. `body` is synchronous, so it cannot await. It must not block, call out to an
    /// observer, or call back into this revision, because the lock is not recursive.
    func withCurrent<Result>(_ body: (Current) throws -> Result) rethrows -> Result {
        lock.lock(); defer { lock.unlock() }
        return try body(Current(revision: revision, latest: latest))
    }

    /// The revision as it stands inside `withCurrent`.
    struct Current {
        fileprivate let revision: UInt64
        fileprivate let latest: HydrangeaServingRevocation?

        /// Nil while `permit` is current; otherwise why the revision last moved.
        func revocation(of permit: HydrangeaServingPermit) -> HydrangeaServingRevocation? {
            permit.revision == revision ? nil : latest
        }
    }
}

/// Why the serving revision last moved.
enum HydrangeaServingRevocation: Sendable, Equatable {
    /// `source` stopped verifying: a live failure (with its message), an identity reset, or a
    /// transition away from `.verified`.
    case gate(HydrangeaPersistenceSourceID, message: String)
    /// The node's `stop()`.
    case stop
}

/// Set while the node's own background work runs: the persistence-failure recovery and the run
/// watchdog. The coordinator tags each preparation that such work starts or joins, so `stop()`
/// can drain them without waiting on a caller's own; once cancelled, that work starts and joins
/// no preparation.
enum HydrangeaBackgroundWork {
    @TaskLocal static var isActive = false
}
