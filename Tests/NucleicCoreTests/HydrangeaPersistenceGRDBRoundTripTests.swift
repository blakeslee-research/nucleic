import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

#if canImport(Darwin)
@Suite("Hydrangea persistence GRDB round trip", .serialized)
struct HydrangeaPersistenceGRDBRoundTripTests {
    private let markerDate = Date(timeIntervalSince1970: 1_800_000_077)

    @Test("real GRDB upgrade, downgrade, and re-upgrade preserve rows and identity")
    func realGRDBRoundTrip() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertEightVerified(await first.coordinator.statuses())
        #expect(try await first.coordinator.sessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.nullSession.id.rawValue, originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: fixture.presentSession.id.rawValue,
                originDeviceID: "origin-upgrade-one"),
        ])
        #expect(try await first.nodeDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-upgrade-one"])
        let importedFirst = try #require(
            fixture.nodeSecrets.value(account: HostIdentityStore.account))
        #expect(importedFirst == fixture.firstIdentity.exportRaw())
        #expect(try DeviceIdentity(importingRaw: importedFirst).fingerprint
            == fixture.firstIdentity.fingerprint)
        #expect(fixture.generator.count == 0)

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

        // A downgraded build edits GRDB and the frozen secret account directly.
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
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: HostIdentityStore.account,
            data: fixture.secondIdentity.exportRaw()) == .success)

        let second = fixture.makeRun()
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertEightVerified(await second.coordinator.statuses())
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
        let importedSecond = try #require(
            fixture.nodeSecrets.value(account: HostIdentityStore.account))
        #expect(importedSecond == fixture.secondIdentity.exportRaw())
        #expect(try DeviceIdentity(importingRaw: importedSecond).fingerprint
            == fixture.secondIdentity.fingerprint)
        #expect(fixture.generator.count == 0)

        let reopenedDatabase = try GRDBMetadataStore(path: fixture.databaseURL.path)
        #expect(try await reopenedDatabase.hydrangeaSessionAttributions()
            == expectedAttributions)
        #expect(try await reopenedDatabase.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])
    }

    private func makeFixture() async throws -> GRDBRoundTripFixture {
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
        let adapter = HydrangeaLegacyPersistenceAdapter(
            database: database, verifyingDefaults: verifyingDefaults,
            pairedDevicesURL: pairedDevicesURL)
        let mirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-grdb"),
            originProjectID: project.id, hostID: "host-grdb", summary: nil,
            updatedAt: markerDate)
        try await adapter.replaceDocument(try canonical([mirror]), for: .sessionMirror)
        try await adapter.replaceDocument(try canonical(HydrangeaLegacySettingsDocument(
            storageMode: .all, diskCapGiB: 16, snapshotSeconds: 30,
            relayAllowed: false, paranoidMode: true)), for: .settings)
        try await adapter.replaceDocument(try canonical([CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate,
            originDeviceID: "device-grdb")]), for: .credentialTombstones)
        let firstIdentity = try DeviceIdentity(importingRaw: Data((1...64).map(UInt8.init)))
        let secondIdentity = try DeviceIdentity(importingRaw: Data((65...128).map(UInt8.init)))
        let legacySecrets = GRDBRoundTripSecretStore(values: [
            HostIdentityStore.account: firstIdentity.exportRaw(),
            RelayCredentialStore.account: Data("relay-grdb.relay-secret".utf8),
        ])
        return GRDBRoundTripFixture(
            root: root, databaseURL: databaseURL, database: database,
            project: project, presentSession: presentSession, nullSession: nullSession,
            paths: paths, pairedDevicesURL: pairedDevicesURL, defaults: defaults,
            suiteName: suiteName, verifyingDefaults: verifyingDefaults,
            adapter: adapter, legacySecrets: legacySecrets,
            nodeSecrets: GRDBRoundTripSecretStore(),
            generator: GRDBRoundTripGenerationCounter(), markerDate: markerDate,
            firstIdentity: firstIdentity, secondIdentity: secondIdentity)
    }

    private func assertEightVerified(_ statuses: [HydrangeaPersistenceGateSnapshot]) {
        let expected = Set(HydrangeaPersistenceSourceID.allCases)
        #expect(expected.count == 8)
        #expect(statuses.count == 8)
        #expect(Set(statuses.map(\.source)) == expected)
        #expect(statuses.allSatisfy { $0.state == .verified })
        #expect(statuses.allSatisfy { $0.state != .unused })
    }

    private func combinedMarkerFixtureURL(_ name: String) throws -> URL {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while directory.path != "/" {
            let url = directory.appendingPathComponent(
                "Tests/NucleicHydrangeaTests/Node/Fixtures/Persistence")
                .appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            directory.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

private struct GRDBRoundTripRun {
    let coordinator: HydrangeaPersistenceCoordinator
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
    let legacySecrets: GRDBRoundTripSecretStore
    let nodeSecrets: GRDBRoundTripSecretStore
    let generator: GRDBRoundTripGenerationCounter
    let markerDate: Date
    let firstIdentity: DeviceIdentity
    let secondIdentity: DeviceIdentity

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
            nodeDispatch: nodeDispatch, gatedDispatch: gatedDispatch)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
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
