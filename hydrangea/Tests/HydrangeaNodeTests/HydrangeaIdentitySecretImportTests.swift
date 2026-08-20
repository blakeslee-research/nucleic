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

    @Test("relay credential rotation and deletion are legacy-first and fail closed")
    func relayCredentialMutationsAreVerified() async throws {
        let legacy = NodeTestVerifiedSecretStore(values: [
            HostIdentityStore.account: DeviceIdentity().exportRaw(),
        ])
        let fixture = try makeFixture(
            legacySecrets: legacy,
            generator: IdentityGenerationCounter().generate)
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))

        let rotated = Data("relay-rotated.new-secret".utf8)
        #expect(fixture.runtime.relaySecretStore.writeSecret(
            service: nil, account: RelayCredentialStore.account, data: rotated) == .success)
        #expect(legacy.stored(account: RelayCredentialStore.account) == rotated)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == rotated)
        #expect(fixture.runtime.relaySecretStore.removeSecret(
            service: nil, account: RelayCredentialStore.account) == .success)
        #expect(legacy.stored(account: RelayCredentialStore.account) == nil)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == nil)

        fixture.nodeSecrets.failWrites(for: RelayCredentialStore.account)
        let denied = Data("relay-legacy.second-denied".utf8)
        guard case .failure = fixture.runtime.relaySecretStore.writeSecret(
            service: nil, account: RelayCredentialStore.account, data: denied)
        else {
            Issue.record("node-side relay denial was acknowledged")
            return
        }
        #expect(legacy.stored(account: RelayCredentialStore.account) == denied)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == nil)
        #expect(!fixture.runtime.relaySecretStoreIsEnabled)
        for _ in 0..<100 {
            if (await fixture.coordinator.status(for: .relayCredential))?.state == .failed {
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect((await fixture.coordinator.status(for: .relayCredential))?.state == .failed)
    }

    @Test("relay legacy-store denial stops before the node store")
    func relayLegacyDenialStopsFirst() async throws {
        let legacy = NodeTestVerifiedSecretStore(values: [
            HostIdentityStore.account: DeviceIdentity().exportRaw(),
        ])
        let fixture = try makeFixture(
            legacySecrets: legacy,
            generator: IdentityGenerationCounter().generate)
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        legacy.failWrites(for: RelayCredentialStore.account)

        guard case .failure = fixture.runtime.relaySecretStore.writeSecret(
            service: nil,
            account: RelayCredentialStore.account,
            data: Data("relay-denied.before-node".utf8))
        else {
            Issue.record("legacy relay denial was acknowledged")
            return
        }
        #expect(legacy.stored(account: RelayCredentialStore.account) == nil)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == nil)
        #expect(!fixture.runtime.relaySecretStoreIsEnabled)
    }

    @Test("invalid relay credential bytes fail startup without identity generation")
    func invalidRelayCredentialFailsClosed() async throws {
        let counter = IdentityGenerationCounter()
        let fixture = try makeFixture(
            legacySecrets: NodeTestVerifiedSecretStore(values: [
                HostIdentityStore.account: DeviceIdentity().exportRaw(),
                RelayCredentialStore.account: Data("invalid-without-separator".utf8),
            ]),
            generator: counter.generate)
        defer { fixture.remove() }

        #expect(!(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites)))
        #expect(counter.count == 0)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == nil)
        #expect((await fixture.coordinator.status(for: .relayCredential))?.state == .failed)
        #expect(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.relayCredential.rawValue) == nil)
    }

    @Test("verified reset clears both markers and restart generates exactly once")
    func resetMarkerCoherence() async throws {
        let counter = IdentityGenerationCounter()
        let fixture = try makeFixture(
            legacySecrets: NodeTestVerifiedSecretStore(values: [
                RelayCredentialStore.account: Data("relay-reset.original-secret".utf8),
            ]),
            generator: counter.generate)
        defer { fixture.remove() }

        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect(counter.count == 1)
        let original = try HostIdentityStore.load(from: fixture.runtime.identitySecretStore)
        let room = Data("room-host.room-secret".utf8)
        #expect(fixture.runtime.identitySecretStore.writeSecret(
            service: nil, account: RelayRoomCredentialStore.account, data: room) == .success)
        #expect(fixture.legacySecrets.stored(account: RelayRoomCredentialStore.account) == room)
        #expect(fixture.nodeSecrets.stored(account: RelayRoomCredentialStore.account) == room)

        try await fixture.coordinator.resetIdentityAndPairings()
        #expect(fixture.legacySecrets.stored(account: RelayRoomCredentialStore.account) == nil)
        #expect(fixture.nodeSecrets.stored(account: RelayRoomCredentialStore.account) == nil)
        #expect(fixture.legacySecrets.stored(account: RelayCredentialStore.account) == nil)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account) == nil)
        #expect(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.hostIdentity.rawValue) == nil)
        #expect(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue) == nil)
        #expect(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.relayCredential.rawValue) == nil)
        #expect(!fixture.runtime.relaySecretStoreIsEnabled)
        #expect((await fixture.coordinator.status(for: .hostIdentity))?.state == .blocked)
        #expect((await fixture.coordinator.status(for: .pairedDevices))?.state == .blocked)

        let beforeRestart = counter.count
        let restarted = HydrangeaPersistenceCoordinator(runtime: fixture.runtime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(counter.count - beforeRestart == 1)
        let replacement = try HostIdentityStore.load(from: fixture.runtime.identitySecretStore)
        #expect(replacement.fingerprint != original.fingerprint)
        let identityMarker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.hostIdentity.rawValue))
        let pairingMarker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.pairedDevices.rawValue))
        let relayMarker = try #require(await fixture.markers.marker(
            for: HydrangeaPersistenceSourceID.relayCredential.rawValue))
        #expect(identityMarker.fingerprint == identityMarker.destinationFingerprint)
        #expect(pairingMarker.fingerprint == pairingMarker.destinationFingerprint)
        #expect(relayMarker.fingerprint == relayMarker.destinationFingerprint)
        #expect(relayMarker.byteCount == 0)
        #expect(fixture.runtime.relaySecretStoreIsEnabled)
    }

    @Test("reset guard rejects running and stopped nodes before teardown")
    func resetGuardIsFirstForRunningAndStoppedNodes() async throws {
        let stoppedHarness = NodeTestRuntime()
        let stopped = stoppedHarness.makeNode(enabled: [.lan])
        await expectNotPrepared { try await stopped.resetIdentityAndPairings() }
        #expect(stoppedHarness.snapshot().hosts.isEmpty)

        let runningHarness = NodeTestRuntime()
        let running = runningHarness.makeNode(enabled: [.lan])
        await running.start()
        #expect(runningHarness.snapshot().committedGenerationIDs.count == 1)
        await expectNotPrepared { try await running.resetIdentityAndPairings() }
        let after = runningHarness.snapshot()
        #expect(after.hosts.count == 1)
        #expect(after.hosts[0].stopCalls == 0)
        await running.stop()

        let sourceFiles = existingResetSourceFiles()
        #expect(!sourceFiles.isEmpty)
        let firstStatement =
            "public func resetIdentityAndPairings() async throws {\n"
            + "        guard await persistenceCoordinator.requireVerified"
            + "(.hostIdentity, .pairedDevices) else {"
        for file in sourceFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(source.contains(firstStatement), "reset guard moved in \(file.path)")
        }
    }

    private func expectNotPrepared(
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            Issue.record("reset unexpectedly crossed an unverified gate")
        } catch let error as HydrangeaPersistenceError {
            #expect(error == .notPrepared([.hostIdentity, .pairedDevices]))
        } catch {
            Issue.record("unexpected reset error: \(error)")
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

    private func existingResetSourceFiles() -> [URL] {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var packageRoot: URL?
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            if packageRoot == nil, FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Package.swift").path)
            {
                packageRoot = root
            }
            let parent = root.deletingLastPathComponent()
            guard parent.path != root.path else {
                guard let packageRoot else { return [] }
                root = packageRoot
                break
            }
            root = parent
        }
        let relativePaths = [
            "hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift",
            "Sources/HydrangeaNode/HydrangeaNode.swift",
            "Sources/NucleicCore/Node/HydrangeaNode.swift",
        ]
        return relativePaths.map(root.appendingPathComponent)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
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
