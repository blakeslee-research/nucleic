import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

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

    @Test func removeIsPersisted() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FilePairedDeviceStore(url: url)
        await store.upsert(device("a"))
        await store.upsert(device("b"))
        await store.remove("a")

        let reopened = FilePairedDeviceStore(url: url)
        #expect(await reopened.device("a") == nil)
        #expect(await reopened.device("b") != nil)
        #expect(await reopened.all().count == 1)
    }

    @Test func missingFileLoadsEmpty() async {
        let store = FilePairedDeviceStore(url: tempURL())
        #expect(await store.all().isEmpty)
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
}
