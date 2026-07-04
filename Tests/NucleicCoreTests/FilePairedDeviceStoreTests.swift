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

    /// Mesh P4: a store file written before `kind`/`capabilities` existed must load, defaulting
    /// to an iPhone with no capabilities — no migration, no data loss.
    @Test func preMeshPinDecodesWithDefaults() throws {
        // The exact JSON a pre-mesh host wrote (no kind / capabilities keys).
        let legacyJSON = """
        [{"deviceID":"iphone-1","label":"iPhone","staticPublicKey":"\(Data(repeating: 0xAB, count: 32).base64EncodedString())",\
        "scope":"control","pushToken":"tok","pairedAt":760000000,"lastSeenAt":760000500}]
        """
        let devices = try JSONDecoder().decode([PairedDevice].self, from: Data(legacyJSON.utf8))
        #expect(devices.count == 1)
        #expect(devices[0].kind == .iphone)
        #expect(devices[0].capabilities == .none)
        #expect(devices[0].deviceID == "iphone-1")
        // Mesh P4 remainder: addresses joined after kind/capabilities — same default rule.
        #expect(devices[0].addresses == nil)
    }

    /// A store file from the P4-foundation era (kind/capabilities, no addresses) also loads.
    @Test func foundationEraPinDecodesWithoutAddresses() throws {
        let json = """
        [{"deviceID":"mac-b","label":"Work Mac","staticPublicKey":"\(Data(repeating: 0xCD, count: 32).base64EncodedString())",\
        "scope":"control","pairedAt":760000000,"kind":"mac","capabilities":{"canHost":true,"canRunAgents":true}}]
        """
        let devices = try JSONDecoder().decode([PairedDevice].self, from: Data(json.utf8))
        #expect(devices.count == 1)
        #expect(devices[0].kind == .mac)
        #expect(devices[0].capabilities == .hostAndAgents)
        #expect(devices[0].addresses == nil)
    }

    @Test func meshFieldsRoundTripThroughTheStore() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var mac = device("mac-b")
        mac.kind = .mac
        mac.capabilities = .hostAndAgents
        mac.addresses = PeerAddresses(
            lanHint: "192.168.1.20:52341", tailnet: "100.64.0.7",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let store = FilePairedDeviceStore(url: url)
        await store.upsert(mac)

        let reopened = FilePairedDeviceStore(url: url)
        let loaded = await reopened.device("mac-b")
        #expect(loaded?.kind == .mac)
        #expect(loaded?.capabilities == .hostAndAgents)
        #expect(loaded?.addresses?.lanHint == "192.168.1.20:52341")
        #expect(loaded?.addresses?.tailnet == "100.64.0.7")
    }
}
