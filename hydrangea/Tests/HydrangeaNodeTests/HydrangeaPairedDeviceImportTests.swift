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

