import Foundation
import GRDB
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

#if canImport(Darwin)
/// The secret medium behind the two logical stores (§6.3: "two independent test secret stores").
/// `keychainIndependent` and `keychainAliased` drive the real `KeychainSecretStore` — the
/// production backend — scoped to a throwaway service so the machine's real `service: nil`
/// identity item is never touched. `keychainAliased` is the production shape, where the legacy
/// and node stores resolve to the same item (`SecretStores.default` for both).
enum GRDBRoundTripSecretMedium: String, CaseIterable, Sendable {
    case inMemory
    case keychainIndependent
    case keychainAliased
}

/// §7.4 step 2: "upgrade→downgrade→upgrade for files, real GRDB, UserDefaults and secret-store
/// data, including host-key fingerprint preservation on both upgrade legs." The Linux twin
/// (`HydrangeaPersistenceGateRealMediaRoundTripTests`) covers files/defaults/secrets without
/// SQLite; this suite runs every source against a reopened real `GRDBMetadataStore`, real
/// `UserDefaults`, real files, and (per `medium`) the real Keychain backend.
@Suite("Hydrangea persistence GRDB round trip", .serialized)
struct HydrangeaPersistenceGRDBRoundTripTests {
    private let markerDate = Date(timeIntervalSince1970: 1_800_000_077)

    @Test(
        "real GRDB upgrade, downgrade, and re-upgrade preserve rows and identity",
        arguments: GRDBRoundTripSecretMedium.allCases)
    func realGRDBRoundTrip(medium: GRDBRoundTripSecretMedium) async throws {
        let fixture = try await makeFixture(medium: medium)
        defer { fixture.cleanup() }

        // ---- Upgrade 1 ---------------------------------------------------------------------
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertEightVerified(await first.coordinator.statuses())
        try assertCompleteEnvelope(at: fixture.paths.importMarkers)
        #expect(try await first.coordinator.sessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.nullSession.id.rawValue, originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.presentSession.id.rawValue,
                originDeviceID: "origin-upgrade-one"),
        ])
        #expect(try await first.nodeDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-upgrade-one"])
        #expect(try await first.coordinator.sessionMirrors() == [fixture.initialMirror])
        #expect(try await first.coordinator.credentialTombstones() == [fixture.initialTombstone])
        let importedSettings = try await first.coordinator.settingsSnapshot()
        #expect(importedSettings.storageMode == .all)
        #expect(importedSettings.diskCapGiB == 16)
        #expect(importedSettings.snapshotSeconds == 30)
        #expect(!importedSettings.relayAllowed)
        #expect(importedSettings.paranoidMode)
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)?
            .devices.map(\.deviceID) == ["phone-grdb-initial"])
        try assertHostKey(fixture, expected: fixture.firstIdentity, leg: "upgrade 1")
        try assertSentinels(fixture)

        // Phase 7 writes through both GRDB legs before acknowledging the mutation.
        try await first.coordinator.setSessionAttribution(
            sessionID: fixture.presentSession.id.rawValue,
            originDeviceID: "origin-node-write")
        try await first.gatedDispatch.enqueueMeshDispatch(MeshDispatchRecord(
            id: "dispatch-node-write", projectID: fixture.project.id,
            message: "Node write", model: nil, effort: nil, auto: nil,
            createdAt: markerDate.addingTimeInterval(1)))
        #expect(try await fixture.database.hydrangeaSessionAttributions().first(where: {
            $0.sessionID == fixture.presentSession.id.rawValue
        })?.originDeviceID == "origin-node-write")
        #expect(try await fixture.database.queuedMeshDispatches().map(\.id)
            == ["dispatch-upgrade-one", "dispatch-node-write"])

        // ... and through every non-GRDB rollback medium, readable by the old binary's stores.
        let nodeMirror = fixture.mirror("node", offset: 1)
        try await first.coordinator.replaceSessionMirrors([nodeMirror])
        _ = try await first.coordinator.applySettings(HydrangeaSettingsPatch(
            diskCapGiB: 48, snapshotSeconds: 60, relayAllowed: true))
        let nodeTombstone = CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate.addingTimeInterval(1),
            originDeviceID: "device-node")
        _ = try await first.coordinator.recordCredentialTombstones([nodeTombstone])
        #expect(first.runtime.relaySecretStore.writeSecret(
            service: nil, account: RelayCredentialStore.account,
            data: fixture.relayNode) == .success)
        let paired = await first.coordinator.makePairedDeviceStore { InMemoryPairedDeviceStore() }
        await paired.upsert(fixture.device("phone-grdb-node", key: 0x41, offset: 1))

        #expect(HydrangeaSessionMirrorStore(defaults: fixture.defaults).all() == [nodeMirror])
        #expect(CredentialTombstoneStore(defaults: fixture.defaults).all() == [nodeTombstone])
        let written = fixture.rawDomain()
        #expect(written[HydrangeaNodeSettings.diskCapGiBKey] as? Int == 48)
        #expect(written[HydrangeaNodeSettings.snapshotSecondsKey] as? Int == 60)
        #expect(written[HydrangeaNodeSettings.relayAllowedKey] as? Bool == true)
        #expect(written[HydrangeaNodeSettings.storageModeKey] as? String == "all")
        #expect(await FilePairedDeviceStore(url: fixture.pairedDevicesURL).all()
            .map(\.deviceID).sorted() == ["phone-grdb-initial", "phone-grdb-node"])
        #expect(try HostIdentityStore.load(from: fixture.legacySecrets).fingerprint
            == fixture.firstIdentity.fingerprint)
        #expect(try RelayCredentialStore.load(from: fixture.legacySecrets)?.bearer
            == String(decoding: fixture.relayNode, as: UTF8.self))

        // Ordinary full-row saves are structurally unable to overwrite the origin column.
        let staleOrdinarySave = Session(
            id: fixture.presentSession.id, projectID: fixture.project.id,
            backend: .claudeCode, title: "Stale ordinary save",
            transcriptPath: "/tmp/stale.jsonl",
            hydrangeaOriginDeviceID: "origin-stale-full-row",
            createdAt: markerDate, updatedAt: markerDate.addingTimeInterval(1))
        try await fixture.database.saveSession(staleOrdinarySave)
        #expect(try await fixture.database.hydrangeaSessionAttributions().first(where: {
            $0.sessionID == fixture.presentSession.id.rawValue
        })?.originDeviceID == "origin-node-write")

        // ---- Downgrade 1: Phase-6 marker rewrite, then the old binary edits every medium ----
        try rewriteMarkersAsPhaseSix(at: fixture.paths.importMarkers)
        try await fixture.database.deleteHydrangeaSessionAttribution(
            sessionID: fixture.presentSession.id.rawValue)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.nullSession.id.rawValue,
                originDeviceID: "origin-downgrade"))
        try await fixture.database.removeMeshDispatch(id: "dispatch-upgrade-one")
        try await fixture.database.removeMeshDispatch(id: "dispatch-node-write")
        try await fixture.database.enqueueMeshDispatch(MeshDispatchRecord(
            id: "dispatch-downgrade", projectID: fixture.project.id,
            message: "Downgrade", model: "legacy-model", effort: nil, auto: false,
            createdAt: markerDate.addingTimeInterval(2)))
        let downgradedMirror = fixture.mirror("downgrade", offset: 2)
        HydrangeaSessionMirrorStore(defaults: fixture.defaults).replaceAll([downgradedMirror])
        fixture.defaults.removeObject(forKey: CredentialTombstoneStore.defaultsKey)
        fixture.defaults.removeObject(forKey: HydrangeaNodeSettings.storageModeKey)
        fixture.defaults.set(64, forKey: HydrangeaNodeSettings.diskCapGiBKey)
        fixture.defaults.set(90, forKey: HydrangeaNodeSettings.snapshotSecondsKey)
        _ = fixture.defaults.synchronize()
        let downgradedDevice = fixture.device("phone-grdb-downgrade", key: 0x32, offset: 2)
        let oldPaired = FilePairedDeviceStore(url: fixture.pairedDevicesURL)
        await oldPaired.remove("phone-grdb-initial")
        await oldPaired.remove("phone-grdb-node")
        await oldPaired.upsert(downgradedDevice)
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: HostIdentityStore.account,
            data: fixture.secondIdentity.exportRaw()) == .success)
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: RelayCredentialStore.account,
            data: fixture.relayDowngrade) == .success)

        // ---- Upgrade 2 ---------------------------------------------------------------------
        let second = fixture.makeRun()
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertEightVerified(await second.coordinator.statuses())
        try assertCompleteEnvelope(at: fixture.paths.importMarkers)
        let expectedAttributions = [
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.nullSession.id.rawValue,
                originDeviceID: "origin-downgrade"),
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.presentSession.id.rawValue, originDeviceID: nil),
        ]
        #expect(try await second.coordinator.sessionAttributions() == expectedAttributions)
        #expect(try await fixture.database.hydrangeaSessionAttributions()
            == expectedAttributions)
        #expect(try await second.nodeDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])
        #expect(try await fixture.database.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])
        #expect(try await second.coordinator.sessionMirrors() == [downgradedMirror])
        #expect(try await second.coordinator.credentialTombstones().isEmpty)
        let reimported = try await second.coordinator.settingsSnapshot()
        #expect(reimported.storageMode == HydrangeaNodeSettings.storageModeDefault)
        #expect(reimported.diskCapGiB == 64)
        #expect(reimported.snapshotSeconds == 90)
        #expect(reimported.relayAllowed)
        #expect(reimported.paranoidMode)
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)
            == FilePairedDeviceDocument(devices: [downgradedDevice], tombstones: []))
        try assertHostKey(fixture, expected: fixture.secondIdentity, leg: "upgrade 2")
        #expect(fixture.stored(fixture.nodeSecrets, account: RelayCredentialStore.account)
            == fixture.relayDowngrade)
        try assertSentinels(fixture)
        // Presence survives import: the key the downgraded build removed stays removed.
        #expect(fixture.rawDomain()[HydrangeaNodeSettings.storageModeKey] == nil)

        let reopenedDatabase = try GRDBMetadataStore(path: fixture.databaseURL.path)
        #expect(try await reopenedDatabase.hydrangeaSessionAttributions()
            == expectedAttributions)
        #expect(try await reopenedDatabase.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])

        // ---- Downgrade 2 / Upgrade 3: a second cycle returns the original host key -----------
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: HostIdentityStore.account,
            data: fixture.firstIdentity.exportRaw()) == .success)
        #expect(fixture.legacySecrets.removeSecret(
            service: nil, account: RelayCredentialStore.account) == .success)
        let third = fixture.makeRun()
        #expect(await third.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertEightVerified(await third.coordinator.statuses())
        try assertCompleteEnvelope(at: fixture.paths.importMarkers)
        try assertHostKey(fixture, expected: fixture.firstIdentity, leg: "upgrade 3")
        #expect(fixture.stored(fixture.nodeSecrets, account: RelayCredentialStore.account) == nil)
        try assertSentinels(fixture)
    }

    @Test("a real database carries the frozen table and column spellings the old binary reads")
    func realSchemaKeepsFrozenSpellings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-grdb-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("metadata.sqlite")
        _ = try GRDBMetadataStore(path: url.path)

        let queue = try DatabaseQueue(path: url.path)
        let tables = try await queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        #expect(tables.contains("mesh_dispatch"))
        let sessionColumns = try await queue.read { db in
            try Row.fetchAll(db, sql: "PRAGMA table_info(session)").map { $0["name"] as String }
        }
        #expect(sessionColumns.contains("covalence_origin_device_id"))
        #expect(!sessionColumns.contains("carbon_origin_device_id"))
        #expect(sessionColumns.contains("id"))
    }

    // MARK: - Fixture

    private func makeFixture(medium: GRDBRoundTripSecretMedium) async throws
        -> GRDBRoundTripFixture
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-grdb-round-trip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = root.appendingPathComponent("metadata.sqlite")
        let database = try GRDBMetadataStore(path: databaseURL.path)
        let project = Project(
            id: ProjectID(rawValue: "project-grdb-round-trip"), name: "Round Trip",
            rootPath: "/tmp/grdb-round-trip", defaultBranch: "main",
            createdAt: markerDate)
        let presentSession = Session(
            id: SessionID(rawValue: "session-present"), projectID: project.id,
            backend: .claudeCode, title: "Present", transcriptPath: "/tmp/present.jsonl",
            createdAt: markerDate, updatedAt: markerDate)
        let nullSession = Session(
            id: SessionID(rawValue: "session-null"), projectID: project.id,
            backend: .claudeCode, title: "Null", transcriptPath: "/tmp/null.jsonl",
            createdAt: markerDate, updatedAt: markerDate)
        try await database.saveProject(project)
        try await database.saveSession(presentSession)
        try await database.saveSession(nullSession)
        try await database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: presentSession.id.rawValue,
                originDeviceID: "origin-upgrade-one"))
        try await database.enqueueMeshDispatch(MeshDispatchRecord(
            id: "dispatch-upgrade-one", projectID: project.id,
            message: "Upgrade one", model: nil, effort: nil, auto: nil,
            createdAt: markerDate))

        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("Application Support/carbon"))
        try FileManager.default.createDirectory(
            at: paths.importMarkers.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: combinedMarkerFixtureURL("phase6-import-markers.json"))
            .write(to: paths.importMarkers)
        let suiteName = "hydrangea-grdb-round-trip-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let verifyingDefaults = HydrangeaVerifyingUserDefaults(
            defaults: defaults, persistentDomainName: suiteName)
        let pairedDevicesURL = root.appendingPathComponent(
            "Application Support/paired-devices.json")
        try FileManager.default.createDirectory(
            at: pairedDevicesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let adapter = HydrangeaLegacyPersistenceAdapter(
            database: database, verifyingDefaults: verifyingDefaults,
            pairedDevicesURL: pairedDevicesURL)

        // Seeded by the old binary's own store types.
        let mirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-initial"),
            originProjectID: project.id, hostID: "host-initial", summary: nil,
            updatedAt: markerDate)
        HydrangeaSessionMirrorStore(defaults: defaults).replaceAll([mirror])
        let tombstone = CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate, originDeviceID: "device-initial")
        CredentialTombstoneStore(defaults: defaults).record([tombstone])
        defaults.set(HydrangeaStorageMode.all.rawValue, forKey: HydrangeaNodeSettings.storageModeKey)
        defaults.set(16, forKey: HydrangeaNodeSettings.diskCapGiBKey)
        defaults.set(30, forKey: HydrangeaNodeSettings.snapshotSecondsKey)
        defaults.set(false, forKey: HydrangeaNodeSettings.relayAllowedKey)
        defaults.set(true, forKey: HydrangeaNodeSettings.paranoidModeKey)
        _ = defaults.synchronize()
        await FilePairedDeviceStore(url: pairedDevicesURL).upsert(PairedDevice(
            deviceID: "phone-grdb-initial", label: "Initial",
            staticPublicKey: Data(repeating: 0x31, count: 32), scope: .control,
            pairedAt: markerDate))

        let firstIdentity = try DeviceIdentity(importingRaw: Data((1...64).map(UInt8.init)))
        let secondIdentity = try DeviceIdentity(importingRaw: Data((65...128).map(UInt8.init)))
        let runnerSentinel = Data("phase-eleven-runner-sentinel".utf8)
        let secrets = makeSecretStores(medium: medium)
        #expect(secrets.legacy.writeSecret(
            service: nil, account: HostIdentityStore.account,
            data: firstIdentity.exportRaw()) == .success)
        #expect(secrets.legacy.writeSecret(
            service: nil, account: RelayCredentialStore.account,
            data: Data("relay-grdb.relay-secret".utf8)) == .success)
        #expect(secrets.legacy.writeSecret(
            service: nil, account: "com.nucleic.host.runner-pool-credential",
            data: runnerSentinel) == .success)

        let unrelated = paths.durabilityStoreRoot.appendingPathComponent(
            "unrelated-shards/frozen.bin")
        try FileManager.default.createDirectory(
            at: unrelated.deletingLastPathComponent(), withIntermediateDirectories: true)
        let unrelatedBytes = Data("unrelated-carbon-bytes".utf8)
        try unrelatedBytes.write(to: unrelated)

        return GRDBRoundTripFixture(
            root: root, databaseURL: databaseURL, database: database,
            project: project, presentSession: presentSession, nullSession: nullSession,
            paths: paths, pairedDevicesURL: pairedDevicesURL, defaults: defaults,
            suiteName: suiteName, verifyingDefaults: verifyingDefaults,
            adapter: adapter, medium: medium,
            legacySecrets: secrets.legacy, nodeSecrets: secrets.node,
            purgeSecrets: secrets.purge,
            generator: GRDBRoundTripGenerationCounter(), markerDate: markerDate,
            firstIdentity: firstIdentity, secondIdentity: secondIdentity,
            initialMirror: mirror, initialTombstone: tombstone,
            relayNode: Data("relay-node.relay-secret".utf8),
            relayDowngrade: Data("relay-downgrade.relay-secret".utf8),
            runnerSentinel: runnerSentinel, unrelatedURL: unrelated,
            unrelatedBytes: unrelatedBytes)
    }

    private func makeSecretStores(medium: GRDBRoundTripSecretMedium) -> (
        legacy: any VerifiedSecretStore, node: any VerifiedSecretStore,
        purge: @Sendable () -> Void
    ) {
        switch medium {
        case .inMemory:
            return (GRDBRoundTripSecretStore(), GRDBRoundTripSecretStore(), {})
        case .keychainIndependent:
            let token = UUID().uuidString
            let legacy = GRDBServiceScopedSecretStore(
                service: "com.nucleic.tests.hydrangea.gate.\(token).legacy")
            let node = GRDBServiceScopedSecretStore(
                service: "com.nucleic.tests.hydrangea.gate.\(token).node")
            return (legacy, node, { legacy.purge(); node.purge() })
        case .keychainAliased:
            let shared = GRDBServiceScopedSecretStore(
                service: "com.nucleic.tests.hydrangea.gate.\(UUID().uuidString).aliased")
            return (shared, shared, { shared.purge() })
        }
    }

    private func assertEightVerified(_ statuses: [HydrangeaPersistenceGateSnapshot]) {
        let expected = Set(HydrangeaPersistenceSourceID.allCases)
        #expect(expected.count == 8)
        #expect(statuses.count == 8)
        #expect(Set(statuses.map(\.source)) == expected)
        #expect(statuses.allSatisfy { $0.state == .verified })
        #expect(statuses.allSatisfy { $0.state != .unused })
    }

    /// §6.3: "Both upgrade legs compare the imported host-key raw bytes and public-key fingerprint
    /// with the current legacy source and require zero generator calls."
    private func assertHostKey(
        _ fixture: GRDBRoundTripFixture, expected: DeviceIdentity, leg: String
    ) throws {
        let legacy = try #require(
            fixture.stored(fixture.legacySecrets, account: HostIdentityStore.account))
        let node = try #require(
            fixture.stored(fixture.nodeSecrets, account: HostIdentityStore.account))
        #expect(node == legacy, "\(leg): imported host key differs from the current legacy source")
        #expect(legacy == expected.exportRaw(), "\(leg): legacy host key moved")
        #expect(try DeviceIdentity(importingRaw: node).fingerprint == expected.fingerprint)
        #expect(try DeviceIdentity(importingRaw: legacy).fingerprint == expected.fingerprint)
        #expect(try HostIdentityStore.load(from: fixture.legacySecrets).fingerprint
            == expected.fingerprint)
        #expect(try HostIdentityStore.load(from: fixture.nodeSecrets).fingerprint
            == expected.fingerprint)
        #expect(fixture.generator.count == 0, "\(leg): a replacement identity was generated")
    }

    /// The Phase-11 runner credential and unrelated `carbon/` bytes are byte sentinels.
    private func assertSentinels(_ fixture: GRDBRoundTripFixture) throws {
        let runner = "com.nucleic.host.runner-pool-credential"
        #expect(fixture.stored(fixture.legacySecrets, account: runner) == fixture.runnerSentinel)
        if fixture.medium != .keychainAliased {
            #expect(fixture.stored(fixture.nodeSecrets, account: runner) == nil,
                "the deferred runner-pool credential must not be copied")
        }
        #expect(try Data(contentsOf: fixture.unrelatedURL) == fixture.unrelatedBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.rollbackJournal.path))
    }

    /// The marker file must be a complete envelope v1: exactly the eight frozen source IDs and no
    /// secret material.
    private func assertCompleteEnvelope(at url: URL) throws {
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["version", "markers"])
        #expect((object["version"] as? NSNumber)?.intValue == 1)
        let markers = try #require(object["markers"] as? [String: [String: Any]])
        #expect(Set(markers.keys) == Set(HydrangeaPersistenceSourceID.allCases.map(\.rawValue)))
        for (source, marker) in markers {
            #expect(marker["source"] as? String == source)
            #expect((marker["version"] as? NSNumber)?.intValue == 1)
            #expect(marker["destinationFingerprint"] is String)
            #expect(marker["byteCount"] is NSNumber)
        }
        for single in [
            HydrangeaPersistenceSourceID.hostIdentity, .relayCredential,
        ] {
            #expect((markers[single.rawValue]?["recordCount"] as? NSNumber)?.intValue == 1)
        }
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("relay-grdb.relay-secret"))
        #expect(!text.contains(Data((1...64).map(UInt8.init)).base64EncodedString()))
    }

    /// The shipped Phase-6 store decodes the five Phase-6 fields of every row (unknown fields are
    /// discarded) and rewrites the envelope from them — the §6.2 envelope-v1 stripping rewrite.
    private func rewriteMarkersAsPhaseSix(at url: URL) throws {
        struct Row: Codable {
            var source: String
            var version: Int
            var fingerprint: String
            var recordCount: Int
            var completedAt: Date
        }
        struct Envelope: Codable {
            var version: Int
            var markers: [String: Row]
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: url))
        #expect(envelope.version == 1)
        #expect(Set(envelope.markers.keys)
            == Set(HydrangeaPersistenceSourceID.allCases.map(\.rawValue)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(envelope).write(to: url, options: .atomic)
    }

    private func combinedMarkerFixtureURL(_ name: String) throws -> URL {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while directory.path != "/" {
            let url = directory.appendingPathComponent(
                "hydrangea/Tests/HydrangeaNodeTests/Fixtures/Persistence")
                .appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            directory.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }
}

private struct GRDBRoundTripRun {
    let coordinator: HydrangeaPersistenceCoordinator
    let runtime: HydrangeaPersistenceRuntime
    let nodeDispatch: FileMeshDispatchStore
    let gatedDispatch: StartupGatedMeshDispatchStore
}

private struct GRDBRoundTripFixture: @unchecked Sendable {
    let root: URL
    let databaseURL: URL
    let database: GRDBMetadataStore
    let project: Project
    let presentSession: Session
    let nullSession: Session
    let paths: HydrangeaPersistencePaths
    let pairedDevicesURL: URL
    let defaults: UserDefaults
    let suiteName: String
    let verifyingDefaults: HydrangeaVerifyingUserDefaults
    let adapter: HydrangeaLegacyPersistenceAdapter
    let medium: GRDBRoundTripSecretMedium
    let legacySecrets: any VerifiedSecretStore
    let nodeSecrets: any VerifiedSecretStore
    let purgeSecrets: @Sendable () -> Void
    let generator: GRDBRoundTripGenerationCounter
    let markerDate: Date
    let firstIdentity: DeviceIdentity
    let secondIdentity: DeviceIdentity
    let initialMirror: HydrangeaSessionMirror
    let initialTombstone: CredentialTombstone
    let relayNode: Data
    let relayDowngrade: Data
    let runnerSentinel: Data
    let unrelatedURL: URL
    let unrelatedBytes: Data

    func mirror(_ id: String, offset: TimeInterval) -> HydrangeaSessionMirror {
        HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-\(id)"),
            originProjectID: project.id, hostID: "host-\(id)", summary: nil,
            updatedAt: markerDate.addingTimeInterval(offset))
    }

    func device(_ id: String, key: UInt8, offset: TimeInterval) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: key, count: 32),
            scope: .control, pairedAt: markerDate.addingTimeInterval(offset))
    }

    func stored(_ store: any VerifiedSecretStore, account: String) -> Data? {
        guard case .present(let data) = store.readSecret(service: nil, account: account) else {
            return nil
        }
        return data
    }

    func rawDomain() -> [String: Any] {
        _ = defaults.synchronize()
        return defaults.persistentDomain(forName: suiteName) ?? [:]
    }

    func makeRun() -> GRDBRoundTripRun {
        let markers = HydrangeaImportMarkerStore(url: paths.importMarkers)
        let nodeDispatch = FileMeshDispatchStore(
            directory: paths.meshDispatchQueue.deletingLastPathComponent())
        let importer = MeshDispatchImporter(
            legacy: database, node: nodeDispatch, markers: markers,
            now: { markerDate })
        let gatedDispatch = StartupGatedMeshDispatchStore(
            store: DualWriteMeshDispatchStore(primary: nodeDispatch, legacy: database))
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: verifyingDefaults,
            legacyPortFactory: { _ in adapter },
            legacySecretStore: legacySecrets,
            nodeSecretStore: nodeSecrets,
            persistencePaths: paths,
            legacyPairedDevicesURL: pairedDevicesURL,
            importMarkers: markers,
            identityGenerator: generator.generate,
            now: { markerDate },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: {
                await importer.importIfNeeded().completed
            }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await gatedDispatch.enablePersistenceServing() },
                disable: { await gatedDispatch.disablePersistenceServing() },
                isEnabled: { await gatedDispatch.isPersistenceServingEnabled() }))
        return GRDBRoundTripRun(
            coordinator: HydrangeaPersistenceCoordinator(
                runtime: runtime, now: { markerDate }),
            runtime: runtime, nodeDispatch: nodeDispatch, gatedDispatch: gatedDispatch)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        purgeSecrets()
        try? FileManager.default.removeItem(at: root)
    }
}

/// The real `KeychainSecretStore` with `service: nil` rewritten to a throwaway service: the node
/// calls the store with the frozen nil service, and the machine's real identity item (account
/// `com.nucleic.host.identity`, no service) must never be read or overwritten by a test.
private final class GRDBServiceScopedSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let base = KeychainSecretStore()
    private let service: String

    init(service: String) { self.service = service }

    func purge() {
        for account in [
            HostIdentityStore.account, RelayCredentialStore.account,
            "com.nucleic.host.runner-pool-credential",
        ] {
            _ = base.removeSecret(service: service, account: account)
        }
    }

    func readSecret(service _: String?, account: String) -> SecretStoreReadStatus {
        base.readSecret(service: service, account: account)
    }

    func writeSecret(
        service _: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        base.writeSecret(service: service, account: account, data: data)
    }

    func removeSecret(service _: String?, account: String) -> SecretStoreMutationStatus {
        base.removeSecret(service: service, account: account)
    }

    func get(service _: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: nil, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service _: String?, account: String, data: Data) -> Bool {
        writeSecret(service: nil, account: account, data: data) == .success
    }

    func remove(service _: String?, account: String) {
        _ = removeSecret(service: nil, account: account)
    }
}

private final class GRDBRoundTripSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]

    init(values: [String: Data] = [:]) { self.values = values }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.lock()
        values[account] = data
        lock.unlock()
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        values[account] = nil
        lock.unlock()
        return .success
    }

    func get(service: String?, account: String) -> Data? { value(account: account) }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }

    func value(account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }
}

private final class GRDBRoundTripGenerationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var generated = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return generated
    }

    func generate() -> DeviceIdentity {
        lock.lock()
        generated += 1
        lock.unlock()
        return DeviceIdentity()
    }
}
#endif
