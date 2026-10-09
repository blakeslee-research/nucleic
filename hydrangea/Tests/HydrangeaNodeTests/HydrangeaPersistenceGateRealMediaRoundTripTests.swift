import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// §7.4 step 2: "upgrade→downgrade→upgrade for files, real GRDB, UserDefaults and secret-store
/// data, including host-key fingerprint preservation on both upgrade legs."
///
/// `HydrangeaPersistenceUpgradeRoundTripTests` drives the gate through an in-memory rollback port.
/// This suite swaps in the real Linux media for every non-GRDB source — a real `UserDefaults`
/// persistent domain under the literal frozen keys, the real paired-devices file, the real
/// 0600-file secret store (Linux) — and plays the downgraded build with the *old binary's own
/// store types* (`HydrangeaSessionMirrorStore`, `CredentialTombstoneStore`, `FilePairedDeviceStore`,
/// `HostIdentityStore`, `RelayCredentialStore`) so "old binaries still decode what the node left
/// behind" is exercised by the decoders that actually shipped.
@Suite("Hydrangea persistence gate: real-media round trip", .serialized)
struct HydrangeaPersistenceGateRealMediaRoundTripTests {
    @Test("every persistent spelling is the frozen carbon-era literal")
    func frozenSpellings() {
        #expect(HydrangeaPersistenceSourceID.allCases.count == 8)
        #expect(Set(GateFrozen.sourceIDs.keys) == Set(HydrangeaPersistenceSourceID.allCases))
        for (source, literal) in GateFrozen.sourceIDs {
            #expect(source.rawValue == literal)
        }
        #expect(HydrangeaSessionMirrorStore.defaultsKey == GateFrozen.mirrorKey)
        #expect(CredentialTombstoneStore.defaultsKey == GateFrozen.tombstoneKey)
        #expect(HydrangeaNodeSettings.storageModeKey == GateFrozen.storageModeKey)
        #expect(HydrangeaNodeSettings.diskCapGiBKey == GateFrozen.diskCapKey)
        #expect(HydrangeaNodeSettings.snapshotSecondsKey == GateFrozen.snapshotSecondsKey)
        #expect(HydrangeaNodeSettings.relayAllowedKey == GateFrozen.relayAllowedKey)
        #expect(HydrangeaNodeSettings.paranoidModeKey == GateFrozen.paranoidModeKey)
        #expect(HostIdentityStore.account == GateFrozen.identityAccount)
        #expect(RelayCredentialStore.account == GateFrozen.relayAccount)
        #expect(GateFrozen.runnerAccount == "com.nucleic.host.runner-pool-credential")

        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: URL(fileURLWithPath: "/support/carbon"))
        #expect(paths.pairedDevices.path == "/support/carbon/hydrangea/identity/paired-devices.json")
        #expect(paths.credentialTombstones.path
            == "/support/carbon/hydrangea/credentials/tombstones.json")
        #expect(paths.meshDispatchQueue.path == "/support/carbon/hydrangea/dispatch/queue.json")
        #expect(paths.sessionAttribution.path
            == "/support/carbon/hydrangea/mirror/session-attribution.json")
        #expect(paths.sessionMirrors.path == "/support/carbon/hydrangea/mirror/session-mirrors.json")
        #expect(paths.settings.path == "/support/carbon/hydrangea/settings/settings.json")
        #expect(paths.importMarkers.path == "/support/carbon/hydrangea/settings/import-markers.json")
        #expect(paths.rollbackJournal.path
            == "/support/carbon/hydrangea/settings/rollback-journal.json")
    }

    @Test("upgrade, downgrade, upgrade, downgrade, upgrade over real defaults, files and secrets")
    func realMediaRoundTrip() async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let seed = fixture.seed

        // The old binary's writes sit under the literal frozen keys of the real persistent domain.
        let seeded = fixture.rawDomain()
        #expect(seeded[GateFrozen.mirrorKey] is Data)
        #expect(seeded[GateFrozen.tombstoneKey] is Data)
        #expect(seeded[GateFrozen.storageModeKey] as? String == "all")
        #expect(seeded[GateFrozen.diskCapKey] as? Int == 32)
        #expect(seeded[GateFrozen.snapshotSecondsKey] as? Int == 45)
        #expect(seeded[GateFrozen.relayAllowedKey] as? Bool == false)
        #expect(seeded[GateFrozen.paranoidModeKey] as? Bool == true)

        // ---- Upgrade 1 -------------------------------------------------------------------
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await first.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        #expect(try await first.coordinator.sessionMirrors() == [seed.mirror("initial", offset: 0)])
        #expect(try await first.coordinator.credentialTombstones()
            == [seed.tombstone("initial", offset: 0)])
        let imported = try await first.coordinator.settingsSnapshot()
        #expect(imported.storageMode == .all)
        #expect(imported.diskCapGiB == 32)
        #expect(imported.snapshotSeconds == 45)
        #expect(!imported.relayAllowed)
        #expect(imported.paranoidMode)
        #expect(try await first.coordinator.sessionAttributions() == [
            HydrangeaLegacySessionAttribution(sessionID: "session-null", originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-present", originDeviceID: "origin-initial"),
        ])
        #expect(try await first.nodeDispatch.queuedMeshDispatches().map(\.id) == ["dispatch-seed"])
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)?
            .devices.map(\.deviceID) == ["phone-initial"])
        try gateAssertHostKey(fixture, expected: seed.identityA, leg: "upgrade 1")
        try gateAssertSentinels(fixture)

        // Copy, never move: the import left every rollback medium as the old binary wrote it.
        let afterImport = fixture.rawDomain()
        #expect(afterImport[GateFrozen.diskCapKey] as? Int == 32)
        #expect(HydrangeaSessionMirrorStore(defaults: fixture.defaults).all()
            == [seed.mirror("initial", offset: 0)])

        // The node dual-writes each mutable source through to its legacy medium.
        try await first.gatedDispatch.enqueueMeshDispatch(seed.dispatch("node", offset: 1))
        try await first.coordinator.setSessionAttribution(
            sessionID: "session-present", originDeviceID: "origin-node")
        let nodeMirror = seed.mirror("node", offset: 1)
        try await first.coordinator.replaceSessionMirrors([nodeMirror])
        _ = try await first.coordinator.applySettings(HydrangeaSettingsPatch(
            diskCapGiB: 48, snapshotSeconds: 60, relayAllowed: true))
        _ = try await first.coordinator.recordCredentialTombstones([
            seed.tombstone("node", offset: 1),
        ])
        #expect(first.runtime.relaySecretStore.writeSecret(
            service: nil, account: GateFrozen.relayAccount, data: seed.relayNode) == .success)
        let paired = await first.coordinator.makePairedDeviceStore { InMemoryPairedDeviceStore() }
        await paired.upsert(seed.device("phone-node", key: 0x41, scope: .control, offset: 1))

        // Old-binary readback: what a downgrade would find, decoded by the shipped decoders.
        #expect(HydrangeaSessionMirrorStore(defaults: fixture.defaults).all() == [nodeMirror])
        #expect(CredentialTombstoneStore(defaults: fixture.defaults).all()
            == [seed.tombstone("node", offset: 1)])
        let nodeWritten = fixture.rawDomain()
        #expect(nodeWritten[GateFrozen.storageModeKey] as? String == "all")
        #expect(nodeWritten[GateFrozen.diskCapKey] as? Int == 48)
        #expect(nodeWritten[GateFrozen.snapshotSecondsKey] as? Int == 60)
        #expect(nodeWritten[GateFrozen.relayAllowedKey] as? Bool == true)
        #expect(nodeWritten[GateFrozen.paranoidModeKey] as? Bool == true)
        #expect(await FilePairedDeviceStore(url: fixture.legacyPairedDevicesURL).all()
            .map(\.deviceID).sorted() == ["phone-initial", "phone-node"])
        #expect(await fixture.legacyDispatch.snapshot().map(\.id)
            == ["dispatch-node", "dispatch-seed"])
        #expect(try HostIdentityStore.load(from: fixture.legacySecrets).fingerprint
            == seed.identityA.fingerprint)
        #expect(try RelayCredentialStore.load(from: fixture.legacySecrets)?.bearer
            == String(decoding: seed.relayNode, as: UTF8.self))

        // ---- Downgrade 1: the shipped Phase-6 binary rewrites the markers, then edits media ----
        let phaseSix = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            #expect(phaseSix.marker(for: source.rawValue) != nil)
        }
        try phaseSix.write(try #require(phaseSix.marker(
            for: HydrangeaPersistenceSourceID.meshDispatch.rawValue)))

        HydrangeaSessionMirrorStore(defaults: fixture.defaults).replaceAll([
            seed.mirror("downgrade", offset: 2),
        ])
        fixture.defaults.removeObject(forKey: GateFrozen.tombstoneKey)
        fixture.defaults.removeObject(forKey: GateFrozen.storageModeKey)
        fixture.defaults.set(64, forKey: GateFrozen.diskCapKey)
        fixture.defaults.set(90, forKey: GateFrozen.snapshotSecondsKey)
        fixture.defaults.set(true, forKey: GateFrozen.relayAllowedKey)
        fixture.defaults.set(true, forKey: GateFrozen.paranoidModeKey)
        _ = fixture.defaults.synchronize()
        let downgradedDevice = seed.device(
            "phone-downgrade", key: 0x32, scope: .approve, offset: 2)
        let oldPaired = FilePairedDeviceStore(url: fixture.legacyPairedDevicesURL)
        await oldPaired.remove("phone-initial")
        await oldPaired.remove("phone-node")
        await oldPaired.upsert(downgradedDevice)
        try await fixture.legacyDispatch.removeMeshDispatch(id: "dispatch-seed")
        try await fixture.legacyDispatch.removeMeshDispatch(id: "dispatch-node")
        try await fixture.legacyDispatch.enqueueMeshDispatch(
            seed.dispatch("downgrade", offset: 2))
        await fixture.port.replaceAttributionExternally(try gateCanonical([
            HydrangeaLegacySessionAttribution(
                sessionID: "session-added", originDeviceID: "origin-downgrade"),
            HydrangeaLegacySessionAttribution(sessionID: "session-present", originDeviceID: nil),
        ]))
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: GateFrozen.identityAccount,
            data: seed.identityB.exportRaw()) == .success)
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: GateFrozen.relayAccount, data: seed.relayB) == .success)

        // ---- Upgrade 2 -------------------------------------------------------------------
        let second = fixture.makeRun()
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await second.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        #expect(try await second.coordinator.sessionMirrors()
            == [seed.mirror("downgrade", offset: 2)])
        #expect(try await second.coordinator.credentialTombstones().isEmpty)
        let reimported = try await second.coordinator.settingsSnapshot()
        #expect(reimported.storageMode == HydrangeaNodeSettings.storageModeDefault)
        #expect(reimported.diskCapGiB == 64)
        #expect(reimported.snapshotSeconds == 90)
        #expect(reimported.relayAllowed)
        #expect(reimported.paranoidMode)
        #expect(try await second.coordinator.sessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: "session-added", originDeviceID: "origin-downgrade"),
            HydrangeaLegacySessionAttribution(sessionID: "session-present", originDeviceID: nil),
        ])
        #expect(try await second.nodeDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)
            == FilePairedDeviceDocument(devices: [downgradedDevice], tombstones: []))
        try gateAssertHostKey(fixture, expected: seed.identityB, leg: "upgrade 2")
        #expect(fixture.nodeSecrets.stored(account: GateFrozen.relayAccount) == seed.relayB)
        try gateAssertSentinels(fixture)
        // Presence survives import: a settings key the downgraded build removed stays removed.
        #expect(fixture.rawDomain()[GateFrozen.storageModeKey] == nil)
        #expect(fixture.rawDomain()[GateFrozen.tombstoneKey] == nil)

        // ---- Downgrade 2 / Upgrade 3: a second cycle returns the original host key ----------
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: GateFrozen.identityAccount,
            data: seed.identityA.exportRaw()) == .success)
        #expect(fixture.legacySecrets.removeSecret(
            service: nil, account: GateFrozen.relayAccount) == .success)
        HydrangeaSessionMirrorStore(defaults: fixture.defaults).replaceAll([
            seed.mirror("initial", offset: 0),
        ])
        _ = fixture.defaults.synchronize()

        let third = fixture.makeRun()
        #expect(await third.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await third.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        #expect(try await third.coordinator.sessionMirrors() == [seed.mirror("initial", offset: 0)])
        try gateAssertHostKey(fixture, expected: seed.identityA, leg: "upgrade 3")
        #expect(fixture.nodeSecrets.stored(account: GateFrozen.relayAccount) == nil)
        try gateAssertSentinels(fixture)
    }
}
