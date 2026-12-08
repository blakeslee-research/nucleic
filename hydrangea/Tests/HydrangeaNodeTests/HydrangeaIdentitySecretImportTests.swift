import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("Hydrangea identity and secret import")
struct HydrangeaIdentitySecretImportTests {
    @Test("existing identity bytes and fingerprint survive with zero generation")
    func preservesExistingIdentity() async throws {
        let seed = DeviceIdentity()
        let counter = IdentityGenerationCounter()
        let fixture = try makeFixture(
            legacySecrets: NodeTestVerifiedSecretStore(values: [
                HostIdentityStore.account: seed.exportRaw(),
                RelayCredentialStore.account: Data("relay-host.relay-secret".utf8),
            ]),
            generator: counter.generate)
        defer { fixture.remove() }

        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let imported = try HostIdentityStore.load(from: fixture.runtime.identitySecretStore)
        #expect(imported.exportRaw() == seed.exportRaw())
        #expect(imported.fingerprint == seed.fingerprint)
        #expect(fixture.nodeSecrets.stored(account: HostIdentityStore.account) == seed.exportRaw())
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account)
            == Data("relay-host.relay-secret".utf8))
        #expect(counter.count == 0)

        let states = await fixture.coordinator.statuses()
        #expect(Set(states.filter { $0.state == .unused }.map(\.source))
            == HydrangeaPersistenceRequirement.stage74UnusedSources)
        for source in [
            HydrangeaPersistenceSourceID.meshDispatch,
            .hostIdentity,
            .pairedDevices,
            .relayCredential,
        ] {
            #expect(states.first(where: { $0.source == source })?.state == .verified)
        }
        let marker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.hostIdentity.rawValue))
        #expect(marker.recordCount == 1)
        #expect(marker.byteCount == seed.exportRaw().count)
        #expect(marker.fingerprint == marker.destinationFingerprint)
        let relayMarker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.relayCredential.rawValue))
        #expect(relayMarker.recordCount == 1)
        #expect(relayMarker.byteCount == Data("relay-host.relay-secret".utf8).count)
        #expect(relayMarker.fingerprint == relayMarker.destinationFingerprint)
    }

    @Test("identity read denial fails closed without reaching generation")
    func denialNeverGenerates() async throws {
        let counter = IdentityGenerationCounter()
        let fixture = try makeFixture(
            legacySecrets: NodeTestVerifiedSecretStore(
                failingReads: [HostIdentityStore.account]),
            generator: counter.generate)
        defer { fixture.remove() }

        #expect(!(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites)))
        #expect(counter.count == 0)
        #expect(fixture.nodeSecrets.stored(account: HostIdentityStore.account) == nil)
        #expect((await fixture.coordinator.status(for: .hostIdentity))?.state == .failed)
        guard case .failure = fixture.runtime.identitySecretStore.readSecret(
            service: nil, account: HostIdentityStore.account)
        else {
            Issue.record("identity serving opened after a denied import")
            return
        }
    }

    private func makeFixture(
        legacySecrets: NodeTestVerifiedSecretStore,
        generator: @escaping @Sendable () -> DeviceIdentity
    ) throws -> IdentityImportFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-identity-import-\(UUID().uuidString)", isDirectory: true)
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("carbon", isDirectory: true))
        let legacyPairingURL = root.appendingPathComponent("paired-devices.json")
        let markers = HydrangeaImportMarkerStore(url: paths.importMarkers)
        let legacyPort = NodeTestPersistenceLegacyPort()
        let nodeSecrets = NodeTestVerifiedSecretStore()
        let suite = "hydrangea-identity-import-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, domainName: suite),
            legacyPortFactory: { _ in legacyPort },
            legacySecretStore: legacySecrets,
            nodeSecretStore: nodeSecrets,
            persistencePaths: paths,
            legacyPairedDevicesURL: legacyPairingURL,
            importMarkers: markers,
            identityGenerator: generator,
            now: { Date(timeIntervalSince1970: 1_800_000_074) },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { true }))
        return IdentityImportFixture(
            root: root,
            runtime: runtime,
            coordinator: HydrangeaPersistenceCoordinator(runtime: runtime),
            legacySecrets: legacySecrets,
            nodeSecrets: nodeSecrets,
            markers: markers)
    }

}

private struct IdentityImportFixture {
    let root: URL
    let runtime: HydrangeaPersistenceRuntime
    let coordinator: HydrangeaPersistenceCoordinator
    let legacySecrets: NodeTestVerifiedSecretStore
    let nodeSecrets: NodeTestVerifiedSecretStore
    let markers: HydrangeaImportMarkerStore

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private extension HydrangeaPersistenceRuntime {
    var relaySecretStoreIsEnabled: Bool {
        (relaySecretStore as? StartupGatedVerifiedSecretStore)?.isServingEnabled() ?? false
    }
}

private final class IdentityGenerationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func generate() -> DeviceIdentity {
        lock.lock()
        value += 1
        lock.unlock()
        return DeviceIdentity()
    }
}
