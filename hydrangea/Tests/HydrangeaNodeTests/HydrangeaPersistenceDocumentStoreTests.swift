import Foundation
import Testing

@testable import HydrangeaNode

@Suite("Hydrangea persistence document store")
struct HydrangeaPersistenceDocumentStoreTests {
    @Test("all document paths stay under the single durability root")
    func frozenPathsAndSecretJournalFence() throws {
        let root = URL(fileURLWithPath: "/tmp/Application Support/carbon", isDirectory: true)
        let paths = HydrangeaPersistencePaths(durabilityStoreRoot: root)
        #expect(paths.pairedDevices.path.hasSuffix("/carbon/hydrangea/identity/paired-devices.json"))
        #expect(paths.credentialTombstones.path.hasSuffix(
            "/carbon/hydrangea/credentials/tombstones.json"))
        #expect(paths.meshDispatchQueue.path.hasSuffix("/carbon/hydrangea/dispatch/queue.json"))
        #expect(paths.sessionAttribution.path.hasSuffix(
            "/carbon/hydrangea/mirror/session-attribution.json"))
        #expect(paths.sessionMirrors.path.hasSuffix(
            "/carbon/hydrangea/mirror/session-mirrors.json"))
        #expect(paths.settings.path.hasSuffix("/carbon/hydrangea/settings/settings.json"))
        #expect(paths.importMarkers.path.hasSuffix(
            "/carbon/hydrangea/settings/import-markers.json"))
        #expect(paths.rollbackJournal.path.hasSuffix(
            "/carbon/hydrangea/settings/rollback-journal.json"))

        #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.hostIdentity)) {
            try HydrangeaRollbackJournalEntry(
                source: .hostIdentity, legacyFingerprintBeforeWrite: "absent",
                intendedDocument: Data("secret".utf8), createdAt: Date(timeIntervalSince1970: 1))
        }
        let encodedSecret = Data(
            #"{"createdAt":0,"intendedDocument":"c2VjcmV0","legacyFingerprintBeforeWrite":"absent","source":"secret.com.nucleic.host.identity.v1"}"#.utf8)
        #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.hostIdentity)) {
            try JSONDecoder().decode(HydrangeaRollbackJournalEntry.self, from: encodedSecret)
        }
    }

    @Test("writes are deterministic, atomically reopened, and removable")
    func writeReopenAndRemove() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("nested/document.json")
        let document = TestDocument(name: "Hydrangea", values: [3, 1, 2])
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)

        #expect(try await store.read() == nil)
        try await store.write(document)
        #expect(try await store.read() == document)
        #expect(String(decoding: try #require(await store.rawBytes()), as: UTF8.self)
            == #"{"document":{"name":"Hydrangea","values":[3,1,2]},"version":1}"#)

        let reopened = FileHydrangeaDocumentStore<TestDocument>(url: url)
        #expect(try await reopened.read() == document)
        try await reopened.remove()
        #expect(try await reopened.read() == nil)
        try await reopened.remove()
    }

    @Test("corrupt documents fail closed on a fresh medium read")
    func corruptDocumentFailsClosed() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("document.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)
        try await store.write(TestDocument(name: "valid", values: []))
        try Data("not json".utf8).write(to: url, options: .atomic)

        do {
            _ = try await store.read()
            Issue.record("corrupt bytes were accepted")
        } catch let error as FileHydrangeaDocumentStoreError {
            guard case .unreadableDocument = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
    }

    @Test("an unwritable document medium is rejected and never verifies")
    func unwritableDocumentMediumIsRejected() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blocker)
        let url = blocker.appendingPathComponent("document.json")
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)

        await #expect(throws: (any Error).self) {
            try await store.write(TestDocument(name: "must-fail", values: [1]))
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("verifying defaults flush and re-read the injected persistent domain")
    func verifyingDefaultsRoundTrip() throws {
        let suite = "hydrangea-verifying-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("keep-domain", forKey: "sentinel")
        let store = HydrangeaVerifyingUserDefaults(
            defaults: defaults, persistentDomainName: suite)
        let bytes = Data("persisted".utf8)

        try store.set(bytes, forKey: "payload")
        #expect(store.defaults === defaults)
        #expect(try store.data(forKey: "payload") == bytes)
        try store.removeObject(forKey: "payload")
        #expect(try store.data(forKey: "payload") == nil)
    }

    @Test("defaults verification rejects flush, missing-domain, and read-back faults")
    func verifyingDefaultsFaultsFailClosed() throws {
        let suite = "hydrangea-verifying-faults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("keep-domain", forKey: "sentinel")

        let flushFailure = HydrangeaVerifyingUserDefaults(
            defaults: defaults, persistentDomainName: suite,
            synchronize: { false },
            persistentDomain: { defaults.persistentDomain(forName: $0) })
        #expect(throws: HydrangeaVerifyingUserDefaultsError.synchronizationFailed) {
            try flushFailure.set(Data("unverified".utf8), forKey: "payload")
        }

        let missingDomain = HydrangeaVerifyingUserDefaults(
            defaults: defaults, persistentDomainName: suite,
            synchronize: { true }, persistentDomain: { _ in nil })
        #expect(throws: HydrangeaVerifyingUserDefaultsError.missingPersistentDomain(suite)) {
            try missingDomain.set(Data("unverified".utf8), forKey: "payload")
        }

        let mismatch = HydrangeaVerifyingUserDefaults(
            defaults: defaults, persistentDomainName: suite,
            synchronize: { true },
            persistentDomain: { _ in ["sentinel": "keep-domain", "payload": Data("wrong".utf8)] })
        #expect(throws: HydrangeaVerifyingUserDefaultsError.verificationMismatch("payload")) {
            try mismatch.set(Data("intended".utf8), forKey: "payload")
        }
    }

    @Test("future document envelope versions are rejected")
    func futureVersionFailsClosed() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("document.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"document":{"name":"future","values":[]},"version":2}"#.utf8)
            .write(to: url)
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)

        do {
            _ = try await store.read()
            Issue.record("future envelope was accepted")
        } catch let error as FileHydrangeaDocumentStoreError {
            #expect(error == .unsupportedVersion(2))
        }
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-persistence-\(UUID().uuidString)", isDirectory: true)
    }
}

private struct TestDocument: Codable, Sendable, Equatable {
    let name: String
    let values: [Int]
}
