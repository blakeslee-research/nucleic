import Foundation
import Testing
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode

@testable import NucleicCore

@Suite("Hydrangea legacy persistence adapter", .serialized)
struct HydrangeaLegacyPersistenceAdapterTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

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

    private func attributionSession(_ name: String, in project: Project) -> Session {
        Session(
            id: SessionID(rawValue: "session-\(name)"), projectID: project.id,
            backend: .claudeCode, title: name, transcriptPath: "/tmp/\(name).jsonl",
            createdAt: now, updatedAt: now)
    }

    @Test(.timeLimit(.minutes(1)))
    func anInsertionInsideTheReadBackWindowIsStillARealMismatch() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-insert-unserialized"), name: "Insert",
            rootPath: "/insert", defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let born = attributionSession("born", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)

        // The tolerance is deletion-only: a session born in the window, outside the lane that
        // serializes insertions, is a row the snapshot never expected and must fail the gate.
        let database = fixture.database
        await fixture.adapter.setAttributionBeforeReadBackForTesting {
            try? await database.saveSession(born)
            try? await database.upsertHydrangeaSessionAttribution(
                HydrangeaLegacySessionAttribution(
                    sessionID: born.id.rawValue, originDeviceID: "born-origin"))
        }

        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.readBackMismatch(
            .sessionAttribution)) {
            try await fixture.adapter.replaceDocument(
                try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                    sessionID: kept.id.rawValue, originDeviceID: "kept-origin")]),
                for: .sessionAttribution)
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
