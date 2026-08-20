import Foundation
import Testing

@testable import HydrangeaNode

@Suite("Hydrangea settings DTO coding")
struct HydrangeaSettingsDTOCodingTests {
    @Test("frozen defaults, keys, ranges, and snapshot coding stay stable")
    func defaultsAndSnapshotCoding() throws {
        #expect(HydrangeaNodeSettings.storageModeKey == "nucleic.carbon.storageMode")
        #expect(HydrangeaNodeSettings.diskCapGiBKey == "nucleic.carbon.diskCapGiB")
        #expect(HydrangeaNodeSettings.snapshotSecondsKey == "nucleic.carbon.snapshotSeconds")
        #expect(HydrangeaNodeSettings.relayAllowedKey == "nucleic.carbon.relayAllowed")
        #expect(HydrangeaNodeSettings.paranoidModeKey == "nucleic.carbon.paranoidMode")
        let expectedDefaults = try HydrangeaSettingsSnapshot(
            storageMode: .optimize, diskCapGiB: 2, snapshotSeconds: 20,
            relayAllowed: true, paranoidMode: false, revision: 0)
        #expect(HydrangeaSettingsSnapshot.defaults == expectedDefaults)

        let snapshot = try HydrangeaSettingsSnapshot(
            storageMode: .all, diskCapGiB: 64, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true, revision: 7)
        try expectJSON(
            snapshot,
            #"{"diskCapGiB":64,"paranoidMode":true,"relayAllowed":false,"revision":7,"snapshotSeconds":45,"storageMode":"all"}"#)
    }

    @Test("nil patch values are unchanged while explicit resets restore frozen defaults")
    func patchUnchangedVersusReset() throws {
        let snapshot = try HydrangeaSettingsSnapshot(
            storageMode: .all, diskCapGiB: 80, snapshotSeconds: 60,
            relayAllowed: false, paranoidMode: true, revision: 9)
        let patched = try snapshot.applying(HydrangeaSettingsPatch(
            diskCapGiB: 32, reset: [.storageMode, .relayAllowed]))

        #expect(patched.storageMode == .optimize)
        #expect(patched.diskCapGiB == 32)
        #expect(patched.snapshotSeconds == 60)
        #expect(patched.relayAllowed)
        #expect(patched.paranoidMode)
        #expect(patched.revision == 10)
    }

    @Test("invalid ranges and ambiguous reset-plus-change patches are rejected")
    func validation() throws {
        #expect(throws: HydrangeaSettingsValidationError.diskCapGiBOutOfRange(0)) {
            try HydrangeaSettingsSnapshot(
                storageMode: .all, diskCapGiB: 0, snapshotSeconds: 20,
                relayAllowed: true, paranoidMode: false, revision: 0)
        }
        #expect(throws: HydrangeaSettingsValidationError.snapshotSecondsOutOfRange(301)) {
            try HydrangeaSettingsSnapshot(
                storageMode: .all, diskCapGiB: 2, snapshotSeconds: 301,
                relayAllowed: true, paranoidMode: false, revision: 0)
        }
        #expect(throws: HydrangeaSettingsValidationError.conflictingReset(.paranoidMode)) {
            try HydrangeaSettingsSnapshot.defaults.applying(HydrangeaSettingsPatch(
                paranoidMode: true, reset: [.paranoidMode]))
        }
    }

    @Test("patch coding keys and reset ordering are deterministic")
    func patchCoding() throws {
        let patch = HydrangeaSettingsPatch(
            snapshotSeconds: 30, paranoidMode: true,
            reset: [.storageMode, .relayAllowed])
        try expectJSON(
            patch,
            #"{"paranoidMode":true,"reset":["relayAllowed","storageMode"],"snapshotSeconds":30}"#)
    }

    @Test("verified preparation and live patches feed the typed settings consumer in revision order")
    func settingsConsumer() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture()
        defer { fixture.remove() }
        let recorder = SettingsConsumerRecorder()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: fixture.runtime,
            settingsConsumer: { await recorder.record($0) })

        #expect(await coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let changed = try await coordinator.applySettings(HydrangeaSettingsPatch(
            diskCapGiB: 8,
            snapshotSeconds: 45,
            relayAllowed: false,
            paranoidMode: true))
        let snapshots = await recorder.snapshots
        #expect(snapshots.first == .defaults)
        #expect(snapshots.last == changed)
        #expect(snapshots.map(\.revision) == [0, 1])
        #expect(changed.snapshotSeconds == 45)
        // Disk cap, relay policy, and paranoid mode are persistence-only typed values in Stage 7.6;
        // this test deliberately does not claim storage-GC, routing, or sharding behavior.
        #expect(changed.diskCapGiB == 8)
        #expect(!changed.relayAllowed)
        #expect(changed.paranoidMode)
    }

    private func expectJSON<Value: Codable & Equatable>(
        _ value: Value, _ expected: String
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        #expect(String(decoding: data, as: UTF8.self) == expected)
        #expect(try JSONDecoder().decode(Value.self, from: data) == value)
    }
}

private actor SettingsConsumerRecorder {
    private(set) var snapshots: [HydrangeaSettingsSnapshot] = []

    func record(_ snapshot: HydrangeaSettingsSnapshot) {
        snapshots.append(snapshot)
    }
}
