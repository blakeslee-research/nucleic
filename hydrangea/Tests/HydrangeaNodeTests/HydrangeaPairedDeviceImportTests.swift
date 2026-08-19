import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("Hydrangea paired-device import")
struct HydrangeaPairedDeviceImportTests {
    @Test("legacy bare-array bytes import strictly and the old file remains authoritative")
    func importsLegacyRosterWithoutMovingIt() async throws {
        let device = pairedDevice("phone-a")
        let legacyBytes = try JSONEncoder().encode([device])
        let fixture = try makeFixture(legacyPairing: legacyBytes)
        defer { fixture.remove() }

        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let importedDocument = try FilePairedDeviceStore.readDocument(
            from: fixture.paths.pairedDevices)
        let primary = try #require(importedDocument)
        #expect(primary == FilePairedDeviceDocument(devices: [device], tombstones: []))
        #expect(try await fixture.legacyPort.readDocument(for: .pairedDevices) == legacyBytes)
        let marker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue))
        #expect(marker.recordCount == 1)
        #expect(marker.fingerprint == marker.destinationFingerprint)
    }

    @Test("stale marker metadata reimports changed legacy roster instead of failing")
    func staleMarkerReconciles() async throws {
        let first = pairedDevice("phone-a")
        let fixture = try makeFixture(
            legacyPairing: try FilePairedDeviceStore.canonicalBytes(
                FilePairedDeviceDocument(devices: [first], tombstones: [])))
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let oldMarker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue))

        let pending = pairedDevice("phone-b")
        let pendingBytes = try FilePairedDeviceStore.canonicalBytes(
            FilePairedDeviceDocument(devices: [pending], tombstones: []))
        var originalFingerprintBytes = Data([1])
        originalFingerprintBytes.append(try FilePairedDeviceStore.canonicalBytes(
            FilePairedDeviceDocument(devices: [first], tombstones: [])))
        let journal = FileHydrangeaDocumentStore<HydrangeaRollbackJournal>(
            url: fixture.paths.rollbackJournal)
        try await journal.write(HydrangeaRollbackJournal(entries: [
            try HydrangeaRollbackJournalEntry(
                source: .pairedDevices,
                legacyFingerprintBeforeWrite: DeviceIdentity.hostID(
                    ofStaticKey: originalFingerprintBytes),
                intendedDocument: pendingBytes,
                createdAt: Date(timeIntervalSince1970: 1_800_000_073)),
        ]))

        let second = pairedDevice("phone-c")
        let changed = try FilePairedDeviceStore.canonicalBytes(
            FilePairedDeviceDocument(devices: [second], tombstones: []))
        try await fixture.legacyPort.replaceDocument(changed, for: .pairedDevices)
        let restarted = HydrangeaPersistenceCoordinator(runtime: fixture.runtime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect((await restarted.status(for: .pairedDevices))?.state == .verified)
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)
            == FilePairedDeviceDocument(devices: [second], tombstones: []))
        let replacement = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue))
        #expect(replacement.fingerprint != oldMarker.fingerprint)
        #expect(replacement.fingerprint == replacement.destinationFingerprint)
        #expect(try await journal.read() == nil)
    }

    @Test("corrupt legacy bytes fail closed rather than becoming an empty roster")
    func corruptLegacyFailsClosed() async throws {
        let fixture = try makeFixture(legacyPairing: Data("not-json".utf8))
        defer { fixture.remove() }

        #expect(!(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites)))
        #expect((await fixture.coordinator.status(for: .pairedDevices))?.state == .failed)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.pairedDevices.path))
        #expect(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue) == nil)
    }

    @Test("legacy-first dual write rejects an unwritable raw medium before primary write")
    func unwritableLegacyMediumIsRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-pairing-unwritable-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blocker)
        let legacyURL = blocker.appendingPathComponent("paired-devices.json")
        let primaryURL = root.appendingPathComponent("primary/paired-devices.json")
        let failures = PairingFailureProbe()
        let store = FilePairedDeviceStore(
            url: primaryURL,
            rollbackURL: legacyURL,
            persistenceDidFail: { message in await failures.record(message) })

        await store.upsert(pairedDevice("phone-denied"))
        #expect(await failures.count == 1)
        #expect(!FileManager.default.fileExists(atPath: primaryURL.path))
        #expect(throws: (any Error).self) {
            _ = try FilePairedDeviceStore.readDocument(from: legacyURL)
        }
    }

    private func makeFixture(legacyPairing: Data?) throws -> PairingImportFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-pairing-import-\(UUID().uuidString)", isDirectory: true)
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("carbon", isDirectory: true))
        let legacyURL = root.appendingPathComponent("paired-devices.json")
        let legacyPort = NodeTestPersistenceLegacyPort(
            documents: legacyPairing.map { [.pairedDevices: $0] } ?? [:])
        let identity = DeviceIdentity()
        let legacySecrets = NodeTestVerifiedSecretStore(values: [
            HostIdentityStore.account: identity.exportRaw(),
        ])
        let nodeSecrets = NodeTestVerifiedSecretStore()
        let markers = HydrangeaImportMarkerStore(url: paths.importMarkers)
        let suite = "hydrangea-pairing-import-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, domainName: suite),
            legacyPortFactory: { _ in legacyPort },
            legacySecretStore: legacySecrets,
            nodeSecretStore: nodeSecrets,
            persistencePaths: paths,
            legacyPairedDevicesURL: legacyURL,
            importMarkers: markers,
            identityGenerator: {
                Issue.record("seeded identity import reached generation")
                return DeviceIdentity()
            },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { true }))
        return PairingImportFixture(
            root: root,
            paths: paths,
            legacyPort: legacyPort,
            runtime: runtime,
            coordinator: HydrangeaPersistenceCoordinator(runtime: runtime),
            markers: markers)
    }

    private func pairedDevice(_ id: String) -> PairedDevice {
        PairedDevice(
            deviceID: id,
            label: id,
            staticPublicKey: Data(repeating: 0x74, count: 32),
            scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_800_000_074))
    }
}

private struct PairingImportFixture {
    let root: URL
    let paths: HydrangeaPersistencePaths
    let legacyPort: NodeTestPersistenceLegacyPort
    let runtime: HydrangeaPersistenceRuntime
    let coordinator: HydrangeaPersistenceCoordinator
    let markers: HydrangeaImportMarkerStore

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private actor PairingFailureProbe {
    private(set) var count = 0
    func record(_ message: String) { count += 1 }
}
