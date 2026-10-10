import Foundation
import Testing
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode

@testable import NucleicCore

@Suite("Hydrangea legacy persistence adapter", .serialized)
struct HydrangeaLegacyPersistenceAdapterTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func liveConstructionUsesStandardDefaultsAndExplicitDomain() throws {
        let database = try GRDBMetadataStore(path: nil)
        let adapter = HydrangeaLegacyPersistenceAdapter.live(
            database: database,
            pairedDevicesURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("unused-paired-devices.json"),
            persistentDomainName: "xyz.blakeslee.nucleic")

        #expect(adapter.verifyingDefaults.defaults === UserDefaults.standard)
        #expect(adapter.verifyingDefaults.persistentDomainName == "xyz.blakeslee.nucleic")
    }

    @Test func defaultsRowsUseOneInjectedInstanceAndStrictRawDomain() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "session-z"),
            originProjectID: ProjectID(rawValue: "project-a"), hostID: "host-1",
            summary: nil, updatedAt: now)
        let stone = CredentialTombstone(
            kind: .codexAuth, deletedAt: now, originDeviceID: "device-a")
        let settings = try HydrangeaLegacySettingsDocument(
            storageMode: .all, diskCapGiB: 16, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true)

        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([mirror]), for: .sessionMirror)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([stone]), for: .credentialTombstones)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode(settings), for: .settings)

        let mirrorBytes = try #require(await fixture.adapter.readDocument(for: .sessionMirror))
        #expect(try JSONDecoder().decode([HydrangeaSessionMirror].self, from: mirrorBytes)
            == [mirror])
        let stoneBytes = try #require(
            await fixture.adapter.readDocument(for: .credentialTombstones))
        #expect(try JSONDecoder().decode([CredentialTombstone].self, from: stoneBytes)
            == [stone])
        let settingsBytes = try #require(await fixture.adapter.readDocument(for: .settings))
        let decodedSettings = try JSONDecoder().decode(
            HydrangeaLegacySettingsDocument.self, from: settingsBytes)
        #expect(decodedSettings == settings)
        #expect(try decodedSettings.resolvedSnapshot(revision: 9) == HydrangeaSettingsSnapshot(
            storageMode: .all, diskCapGiB: 16, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true, revision: 9))

        fixture.defaults.set("wrong-type", forKey: HydrangeaNodeSettings.diskCapGiBKey)
        await #expect(throws: HydrangeaVerifyingUserDefaultsError.typeMismatch(
            key: HydrangeaNodeSettings.diskCapGiBKey, expected: "Int")) {
            _ = try await fixture.adapter.readDocument(for: .settings)
        }
    }

    @Test func pairedDevicesAcceptLegacyArrayAndRejectUnwritableMedium() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let device = PairedDevice(
            deviceID: "device-b", label: "Phone", staticPublicKey: Data([1, 2, 3]),
            pairedAt: now)
        let legacyArray = try JSONEncoder().encode([device])

        try await fixture.adapter.replaceDocument(legacyArray, for: .pairedDevices)
        let canonical = try #require(await fixture.adapter.readDocument(for: .pairedDevices))
        let raw = try JSONSerialization.jsonObject(with: canonical) as? [String: Any]
        #expect((raw?["devices"] as? [[String: Any]])?.count == 1)
        #expect((raw?["tombstones"] as? [[String: Any]])?.isEmpty == true)

        let blocker = fixture.root.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blocker)
        let unwritable = HydrangeaLegacyPersistenceAdapter(
            database: fixture.database,
            verifyingDefaults: fixture.adapter.verifyingDefaults,
            pairedDevicesURL: blocker.appendingPathComponent("paired-devices.json"))
        await #expect(throws: (any Error).self) {
            try await unwritable.replaceDocument(legacyArray, for: .pairedDevices)
        }
        #expect(!FileManager.default.fileExists(
            atPath: blocker.appendingPathComponent("paired-devices.json").path))
    }

    @Test func originAndDispatchRowsAreCanonicalAndStrict() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-a"), name: "Demo", rootPath: "/repo",
            defaultBranch: "main", createdAt: now)
        let session = Session(
            id: SessionID(rawValue: "session-a"), projectID: project.id,
            backend: .claudeCode, title: "Legacy", transcriptPath: "/tmp/a.jsonl",
            createdAt: now, updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(session)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue, originDeviceID: "device-old"))

        let attributionBytes = try #require(
            await fixture.adapter.readDocument(for: .sessionAttribution))
        var attributions = try JSONDecoder().decode(
            [HydrangeaLegacySessionAttribution].self, from: attributionBytes)
        #expect(attributions == [HydrangeaLegacySessionAttribution(
            sessionID: session.id.rawValue, originDeviceID: "device-old")])
        attributions = [HydrangeaLegacySessionAttribution(
            sessionID: session.id.rawValue, originDeviceID: "device-new")]
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode(attributions), for: .sessionAttribution)
        #expect(try await fixture.database.hydrangeaSessionAttributions() == attributions)

        let dispatch = MeshDispatchRecord(
            id: "dispatch-a", projectID: project.id, message: "Run it", model: nil,
            effort: nil, auto: nil, createdAt: now)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([dispatch]), for: .meshDispatch)
        #expect(try await fixture.database.queuedMeshDispatches() == [dispatch])
        let duplicate = try JSONEncoder().encode([dispatch, dispatch])
        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.duplicateRecord(
            .meshDispatch, dispatch.id)) {
            try await fixture.adapter.replaceDocument(duplicate, for: .meshDispatch)
        }
    }

    @Test func attributionReconcileAdoptsOnlySessionsMissingFromTheDocument() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-adopt"), name: "Adopt", rootPath: "/adopt",
            defaultBranch: "main", createdAt: now)
        let known = Session(
            id: SessionID(rawValue: "session-known"), projectID: project.id,
            backend: .claudeCode, title: "Known", transcriptPath: "/tmp/known.jsonl",
            createdAt: now, updatedAt: now)
        let extra = Session(
            id: SessionID(rawValue: "session-extra"), projectID: project.id,
            backend: .claudeCode, title: "Extra", transcriptPath: "/tmp/extra.jsonl",
            createdAt: now, updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(known)
        try await fixture.database.saveSession(extra)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: known.id.rawValue, originDeviceID: "known-old"))
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: extra.id.rawValue, originDeviceID: "extra-existing"))

        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                sessionID: known.id.rawValue, originDeviceID: "known-desired")]),
            for: .sessionAttribution)

        let rows = try await fixture.database.hydrangeaSessionAttributions()
        #expect(rows.first { $0.sessionID == known.id.rawValue }?.originDeviceID
            == "known-desired")
        #expect(rows.first { $0.sessionID == extra.id.rawValue }?.originDeviceID
            == "extra-existing")
    }

    @Test func attributionReconcileRejectsDocumentSessionsMissingFromTheDatabase() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-reject"), name: "Reject", rootPath: "/reject",
            defaultBranch: "main", createdAt: now)
        let existing = Session(
            id: SessionID(rawValue: "session-existing"), projectID: project.id,
            backend: .claudeCode, title: "Existing", transcriptPath: "/tmp/existing.jsonl",
            createdAt: now, updatedAt: now)
        let original = HydrangeaLegacySessionAttribution(
            sessionID: existing.id.rawValue, originDeviceID: "existing-origin")
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(existing)
        try await fixture.database.upsertHydrangeaSessionAttribution(original)
        let desired = [
            HydrangeaLegacySessionAttribution(
                sessionID: existing.id.rawValue, originDeviceID: "changed-origin"),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-missing", originDeviceID: "missing-origin"),
        ]

        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.sessionSetMismatch) {
            try await fixture.adapter.replaceDocument(
                try JSONEncoder().encode(desired), for: .sessionAttribution)
        }
        #expect(try await fixture.database.hydrangeaSessionAttributions() == [original])
    }

    @Test func secretSourcesCannotEnterTheDocumentAdapter() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.hostIdentity)) {
            _ = try await fixture.adapter.readDocument(for: .hostIdentity)
        }
        await #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.relayCredential)) {
            try await fixture.adapter.replaceDocument(Data("secret".utf8), for: .relayCredential)
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-legacy-adapter-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "hydrangea-legacy-adapter-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("keep-domain", forKey: "fixture-sentinel")
        let database = try GRDBMetadataStore(path: nil)
        let adapter = HydrangeaLegacyPersistenceAdapter(
            database: database,
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, persistentDomainName: suite),
            pairedDevicesURL: root.appendingPathComponent("paired-devices.json"))
        return Fixture(
            root: root, suite: suite, defaults: defaults,
            database: database, adapter: adapter)
    }

    private struct Fixture {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        let database: GRDBMetadataStore
        let adapter: HydrangeaLegacyPersistenceAdapter

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
