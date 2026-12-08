import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

@Suite struct FilePairedDeviceStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-paired-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("paired-devices.json")
    }

    private func device(_ id: String, key: UInt8 = 0xAB) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: "iPhone", staticPublicKey: Data(repeating: key, count: 32),
            scope: .control, pushToken: "tok-\(id)",
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_700_000_500))
    }

    @Test func persistsAcrossReopen() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FilePairedDeviceStore(url: url)
        await store.upsert(device("iphone-1"))

        // A fresh store at the same path (a host restart) still knows the device — the
        // reconnect regression this fixes.
        let reopened = FilePairedDeviceStore(url: url)
        let loaded = await reopened.device("iphone-1")
        #expect(loaded == device("iphone-1"))
    }

    @Test func corruptFileDegradesToEmpty() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)

        // A corrupt file must never block the sync server from starting.
        let store = FilePairedDeviceStore(url: url)
        #expect(await store.all().isEmpty)
        // …and it recovers by accepting a fresh pairing.
        await store.upsert(device("fresh"))
        #expect(await store.device("fresh") != nil)
    }

    @Test func strictReaderRejectsCorruptionInsteadOfReturningEmpty() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)

        #expect(throws: FilePairedDeviceStoreStrictError.self) {
            _ = try FilePairedDeviceStore.readDocument(from: url)
        }
    }

    @Test func strictRollbackWriteStopsBeforePrimaryWhenLegacyMediumRejects() async throws {
        let root = tempURL().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blocker)
        let primary = root.appendingPathComponent("primary/paired-devices.json")
        let failures = FilePairedFailureCounter()
        let store = FilePairedDeviceStore(
            url: primary,
            rollbackURL: blocker.appendingPathComponent("paired-devices.json"),
            persistenceDidFail: { _ in await failures.record() })

        await store.upsert(device("denied"))
        #expect(await failures.value == 1)
        #expect(!FileManager.default.fileExists(atPath: primary.path))
    }

    // MARK: Mesh "join" — tombstones + envelope persistence

    /// The pre-tombstone on-disk shape (a bare `[PairedDevice]` array) still loads through the new
    /// envelope decoder — no migration, no data loss.
    @Test func legacyBareArrayFileLoads() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyJSON = """
        [{"deviceID":"mac-b","label":"Work Mac","staticPublicKey":"\(Data(repeating: 0xCD, count: 32).base64EncodedString())",\
        "scope":"control","pairedAt":760000000,"kind":"mac","capabilities":{"canHost":true,"canRunAgents":true}}]
        """
        try Data(legacyJSON.utf8).write(to: url)

        let store = FilePairedDeviceStore(url: url)
        #expect(await store.device("mac-b")?.kind == .mac)
        #expect(await store.tombstones().isEmpty)
    }

    /// The file store keeps the tombstone beside the re-paired device, and both survive a reopen in
    /// the existing on-disk shape (a device and a tombstone for one ID were always both
    /// representable, so a build that predates this reads the file unchanged).
    @Test func fileStoreKeepsTheTombstoneOfARePairedDeviceAcrossAReopen() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FilePairedDeviceStore(url: url)
        await store.upsert(device("mac-b"))
        await store.tombstone(MeshTombstone(
            deviceID: "mac-b", revokedAt: Date(timeIntervalSince1970: 1_700_001_000)))
        var revived = device("mac-b")
        revived.pairedAt = Date(timeIntervalSince1970: 1_700_002_000)
        await store.upsert(revived)

        let reopened = FilePairedDeviceStore(url: url)
        #expect(await reopened.device("mac-b")?.pairedAt == Date(timeIntervalSince1970: 1_700_002_000))
        #expect(await reopened.isTombstoned("mac-b"))
        let document = try #require(try FilePairedDeviceStore.readDocument(from: url))
        #expect(document.devices.map(\.deviceID) == ["mac-b"])
        #expect(document.tombstones.map(\.deviceID) == ["mac-b"])
        // A later revocation still removes the re-paired device.
        await reopened.tombstone(MeshTombstone(
            deviceID: "mac-b", revokedAt: Date(timeIntervalSince1970: 1_700_003_000)))
        #expect(await reopened.device("mac-b") == nil)
        #expect(await reopened.tombstones().first?.revokedAt
            == Date(timeIntervalSince1970: 1_700_003_000))
    }

}

private actor FilePairedFailureCounter {
    private(set) var value = 0
    func record() { value += 1 }
}
