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

    /// The fleet gate's whole value is that it survives a peer going quiet — §7.1.1 asks whether
    /// a device "has been seen" advertising a v2 opener, not whether it is connected now. That
    /// only holds if the observation is durable, so this pins the write/read cycle rather than
    /// trusting the in-memory row.
    @Test func wireObservationSurvivesWriteReadCycle() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let observedAt = Date(timeIntervalSince1970: 1_700_000_900)
        var device = device("mac-1")
        device.wireObservation = PeerWireObservation(
            canOpenSealedV2At: observedAt, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: observedAt,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: HydrangeaWireDialect.v2.rawValue,
            negotiatedWireDialect: HydrangeaWireDialect.v1.rawValue,
            channel: .canary, observedAt: observedAt)

        let store = FilePairedDeviceStore(url: url)
        await store.upsert(device)

        let reopened = await FilePairedDeviceStore(url: url).device("mac-1")
        #expect(reopened?.wireObservation?.canOpenSealedV2At == observedAt)
        #expect(reopened?.wireObservation?.lastAdvertisedCanOpenSealedV2 == true)
        // The retention capability is durable for the same reason and by the same path: what a
        // deletion gate needs to know is whether a device *has been seen* honoring pinned restore
        // roots, and the device most likely to be missed is the one that is off today.
        #expect(reopened?.wireObservation?.canRestoreHydrangeaRetainedRootsV1At == observedAt)
        #expect(
            reopened?.wireObservation?.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 == true)
        #expect(reopened?.wireObservation?.maxDecodableWireDialect == 2)
        #expect(reopened?.wireObservation?.negotiatedWireDialect == 1)
        #expect(reopened?.wireObservation?.channel == .canary)
    }

    /// Forward compatibility with every store file already on disk. `PairedDevice` decodes with a
    /// hand-written `init(from:)`, so a missing key would throw rather than default — and this
    /// file predates the fleet gate on every host in the fleet. A throw here would degrade the
    /// whole store to empty (see `corruptFileDegradesToEmpty`), silently unpairing every device.
    @Test func storeFileWithoutWireObservationLoadsAsNeverObserved() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Written by hand rather than by encoding today's type: the point is a payload from a
        // build that had no such field, which today's encoder can no longer produce.
        let key = Data(repeating: 0xAB, count: 32).base64EncodedString()
        let legacy = """
        [{"deviceID":"iphone-1","label":"iPhone","staticPublicKey":"\(key)",\
        "scope":"control","pairedAt":1700000000}]
        """
        try Data(legacy.utf8).write(to: url)

        let loaded = await FilePairedDeviceStore(url: url).device("iphone-1")
        #expect(loaded != nil)
        #expect(loaded?.wireObservation == nil)
    }

    /// The same forward-compatibility question one level down: a store file written *after* the
    /// fleet gate shipped but *before* the retention capability did carries a `wireObservation`
    /// with only the sealed-v2 keys. That record must load as "retention never observed" rather
    /// than throwing — a throw degrades the whole store to empty and unpairs the fleet.
    ///
    /// And the regression shape has to survive the round trip intact, because it is the only
    /// reading persistence can get *wrong in the dangerous direction*: a peer that rolled back to
    /// a build with no restore path stops advertising, and the pair (sticky date kept,
    /// last-advertised `false`) is what distinguishes "confirmed, then regressed" from
    /// "confirmed". Collapse the two on disk and a deletion gate reads a regressed peer as safe.
    @Test func retainedRootsObservationSurvivesLegacyRecordsAndRegression() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Hand-written: a payload from the build between the two slices, which today's encoder
        // can no longer produce.
        let key = Data(repeating: 0xAB, count: 32).base64EncodedString()
        let legacy = """
        [{"deviceID":"mac-1","label":"Mac","staticPublicKey":"\(key)",\
        "scope":"control","pairedAt":1700000000,\
        "wireObservation":{"canOpenSealedV2At":1700000900,\
        "lastAdvertisedCanOpenSealedV2":true,"maxDecodableWireDialect":2}}]
        """
        try Data(legacy.utf8).write(to: url)

        let loaded = await FilePairedDeviceStore(url: url).device("mac-1")
        let observation = try #require(loaded?.wireObservation)
        #expect(observation.lastAdvertisedCanOpenSealedV2 == true)
        #expect(observation.canRestoreHydrangeaRetainedRootsV1At == nil)
        #expect(observation.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 == false)

        // Now the regression shape, through a real write/read cycle.
        let confirmedAt = Date(timeIntervalSince1970: 1_700_000_900)
        var regressed = device("mac-2")
        regressed.wireObservation = PeerWireObservation(
            canRestoreHydrangeaRetainedRootsV1At: confirmedAt,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: false,
            observedAt: Date(timeIntervalSince1970: 1_700_001_000))
        let store = FilePairedDeviceStore(url: url)
        await store.upsert(regressed)

        let reread = try #require(
            await FilePairedDeviceStore(url: url).device("mac-2")?.wireObservation)
        #expect(reread.canRestoreHydrangeaRetainedRootsV1At == confirmedAt)  // never erased…
        #expect(reread.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 == false)  // …still visible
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
        // A pin from before the relay-membership fields reads them as nil (no relay dial candidate).
        #expect(devices[0].relayMembershipToken == nil)
        #expect(devices[0].relayURL == nil)
    }

    /// The relay-membership fields survive a Codable round-trip so a sibling Mac's relay reconnect
    /// hint persists across a restart (mesh relay-dial healing).
    @Test func relayMembershipSurvivesRoundTrip() throws {
        let original = PairedDevice(
            deviceID: "mac-c", label: "Studio", staticPublicKey: Data(repeating: 0xEF, count: 32),
            scope: .control, pairedAt: Date(timeIntervalSince1970: 760_000_000),
            kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(relayRoomID: "mac-c"),
            relayMembershipToken: "memb-tok", relayURL: "https://relay.example")
        let decoded = try JSONDecoder().decode(
            PairedDevice.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.relayMembershipToken == "memb-tok")
        #expect(decoded.relayURL == "https://relay.example")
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

    @Test func tombstonePersistsAndRemovesDevice() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FilePairedDeviceStore(url: url)
        await store.upsert(device("mac-b"))
        await store.tombstone(MeshTombstone(
            deviceID: "mac-b", revokedAt: Date(timeIntervalSince1970: 1_700_001_000)))

        // The live record is gone and the death is recorded — and both survive a reopen.
        let reopened = FilePairedDeviceStore(url: url)
        #expect(await reopened.device("mac-b") == nil)
        #expect(await reopened.isTombstoned("mac-b"))
        #expect(await reopened.tombstones().count == 1)
    }

    @Test func tombstoneKeepsNewerRevocation() async throws {
        let store = InMemoryPairedDeviceStore()
        await store.tombstone(MeshTombstone(deviceID: "c", revokedAt: Date(timeIntervalSince1970: 200)))
        // An older death for the same device is ignored (keep-newer).
        await store.tombstone(MeshTombstone(deviceID: "c", revokedAt: Date(timeIntervalSince1970: 100)))
        #expect(await store.tombstones().first?.revokedAt == Date(timeIntervalSince1970: 200))
    }

    /// A deliberate re-join (a fresh pin paired *after* the revocation) supersedes a stale
    /// tombstone: the device comes back. The tombstone is kept (tenancy T3, finding 2), so the
    /// revocation is still gossiped to a member that was offline for it; the newer pin wins over it
    /// wherever the two meet.
    @Test func rePairAfterRevokeKeepsTheTombstoneAndTheDevice() async throws {
        let store = InMemoryPairedDeviceStore()
        await store.tombstone(MeshTombstone(deviceID: "c", revokedAt: Date(timeIntervalSince1970: 200)))
        #expect(await store.isTombstoned("c"))

        var revived = device("c")
        revived.pairedAt = Date(timeIntervalSince1970: 300)  // re-paired after the revoke
        await store.upsert(revived)
        #expect(await store.device("c") != nil)
        #expect(await store.isTombstoned("c"))
        #expect(await store.tombstones().first?.revokedAt == Date(timeIntervalSince1970: 200))
        // The same revocation arriving again (gossiped back) leaves the newer pin alone.
        await store.tombstone(MeshTombstone(deviceID: "c", revokedAt: Date(timeIntervalSince1970: 200)))
        #expect(await store.device("c") != nil)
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

    /// A *stale* tombstone (revoked before a live device was re-paired) must not kill that device.
    @Test func staleTombstoneDoesNotKillRepairedDevice() async throws {
        let store = InMemoryPairedDeviceStore()
        var revived = device("c")
        revived.pairedAt = Date(timeIntervalSince1970: 300)
        await store.upsert(revived)
        // A tombstone that predates the current pin is stale — ignored.
        await store.tombstone(MeshTombstone(deviceID: "c", revokedAt: Date(timeIntervalSince1970: 200)))
        #expect(await store.device("c") != nil)
        #expect(await store.isTombstoned("c") == false)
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

private actor FilePairedFailureCounter {
    private(set) var value = 0
    func record() { value += 1 }
}
