import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("Hydrangea persistence upgrade round trip", .serialized)
struct HydrangeaPersistenceUpgradeRoundTripTests {
    private let markerDate = Date(timeIntervalSince1970: 1_800_000_077)

    @Test("complete Phase-7 output remains writable by the Phase-6 store")
    func completeEnvelopeSupportsPhaseSixWrite() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let phaseSixFixture = try Data(contentsOf: fixtureURL("phase6-import-markers.json"))
        let emittedPhaseSixURL = fixture.root.appendingPathComponent("phase6-emitted.json")
        let emittedPhaseSix = PhaseSixImportMarkerStore(url: emittedPhaseSixURL)
        try emittedPhaseSix.write(.dispatchSeed)
        #expect(try Data(contentsOf: emittedPhaseSixURL) == phaseSixFixture)
        try FileManager.default.createDirectory(
            at: fixture.paths.importMarkers.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try phaseSixFixture.write(to: fixture.paths.importMarkers, options: .atomic)

        let phaseSixReader = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        #expect(phaseSixReader.marker(
            for: HydrangeaPersistenceSourceID.meshDispatch.rawValue) == .dispatchSeed)

        let first = fixture.makeRun()
        let initial = await first.coordinator.statuses()
        assertExactStates(initial, state: .blocked)
        #expect(await first.settingsConsumer.count == 0)
        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await first.coordinator.sessionMirrors()
        }
        await #expect(throws: StartupGatedMeshDispatchStore.Error.startupIncomplete) {
            _ = try await first.gatedDispatch.queuedMeshDispatches()
        }

        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertExactStates(await first.coordinator.statuses(), state: .verified)
        #expect(await first.settingsConsumer.count == 1)
        #expect(try await first.gatedDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-seed"])

        let firstIdentity = try #require(
            fixture.nodeSecrets.stored(account: HostIdentityStore.account))
        #expect(firstIdentity == fixture.initialIdentityBytes)
        #expect(try DeviceIdentity(importingRaw: firstIdentity).fingerprint
            == fixture.initialIdentityFingerprint)
        // §6.3: compare against the *current legacy source*, not only the seed constant.
        let legacyIdentityAfterFirst = try #require(
            fixture.legacySecrets.stored(account: HostIdentityStore.account))
        #expect(firstIdentity == legacyIdentityAfterFirst)
        #expect(try DeviceIdentity(importingRaw: legacyIdentityAfterFirst).fingerprint
            == fixture.initialIdentityFingerprint)
        #expect(fixture.identityGenerator.count == 0)

        let phaseSevenBytes = try Data(contentsOf: fixture.paths.importMarkers)
        let checkedPhaseSeven = try Data(contentsOf: fixtureURL("phase7-import-markers.json"))
        #expect(
            phaseSevenBytes == checkedPhaseSeven,
            "captured Phase-7 fixture: \(phaseSevenBytes.base64EncodedString())")
        try assertPhaseSevenMarkerShape(phaseSevenBytes)

        try await exerciseNodeDualWrites(first, fixture: fixture)

        // This is the shipped Phase-6 write path, including its sticky load-failure guard.
        let downgradedStore = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            #expect(downgradedStore.marker(for: source.rawValue) != nil)
        }
        let rewrittenDispatch = try #require(downgradedStore.marker(
            for: HydrangeaPersistenceSourceID.meshDispatch.rawValue))
        try downgradedStore.write(rewrittenDispatch)

        let phaseSevenReopen = HydrangeaImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            let marker = try #require(await phaseSevenReopen.marker(for: source.rawValue))
            #expect(marker.destinationFingerprint == nil)
            #expect(marker.byteCount == nil)
        }

        // A downgraded build changes every mutable legacy medium without touching Phase-7 markers.
        try await applyDowngradeMutations(to: fixture)
        let second = fixture.makeRun(markers: phaseSevenReopen)
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        assertExactStates(await second.coordinator.statuses(), state: .verified)
        #expect(await second.settingsConsumer.count == 1)

        let expectedAttributions = [
            HydrangeaLegacySessionAttribution(
                sessionID: "session-added", originDeviceID: "origin-downgrade"),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-present", originDeviceID: nil),
        ]
        #expect(try await second.coordinator.sessionAttributions() == expectedAttributions)
        #expect(try await second.coordinator.sessionMirrors() == [fixture.downgradedMirror])
        #expect(try await second.coordinator.credentialTombstones().isEmpty)
        let settings = try await second.coordinator.settingsSnapshot()
        #expect(settings.storageMode == HydrangeaNodeSettings.storageModeDefault)
        #expect(settings.diskCapGiB == 64)
        #expect(settings.snapshotSeconds == 90)
        #expect(settings.relayAllowed)
        #expect(settings.paranoidMode)
        #expect(try await second.nodeDispatch.queuedMeshDispatches().map(\.id)
            == ["dispatch-downgrade"])
        #expect(try FilePairedDeviceStore.readDocument(from: fixture.paths.pairedDevices)
            == FilePairedDeviceDocument(devices: [fixture.downgradedDevice], tombstones: []))

        let secondIdentity = try #require(
            fixture.nodeSecrets.stored(account: HostIdentityStore.account))
        #expect(secondIdentity == fixture.downgradedIdentityBytes)
        #expect(try DeviceIdentity(importingRaw: secondIdentity).fingerprint
            == fixture.downgradedIdentityFingerprint)
        let legacyIdentityAfterSecond = try #require(
            fixture.legacySecrets.stored(account: HostIdentityStore.account))
        #expect(secondIdentity == legacyIdentityAfterSecond)
        #expect(try DeviceIdentity(importingRaw: legacyIdentityAfterSecond).fingerprint
            == fixture.downgradedIdentityFingerprint)
        #expect(fixture.identityGenerator.count == 0)
        #expect(fixture.nodeSecrets.stored(account: RelayCredentialStore.account)
            == fixture.downgradedRelayBytes)

        let repairedBytes = try Data(contentsOf: fixture.paths.importMarkers)
        try assertPhaseSevenMarkerShape(repairedBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.paths.rollbackJournal.path))
        #expect(try Data(contentsOf: fixture.unrelatedCarbonURL) == fixture.unrelatedCarbonBytes)
        #expect(fixture.legacySecrets.stored(account: fixture.runnerAccount)
            == fixture.runnerSentinel)
    }

    private func makeFixture() async throws -> RoundTripFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-persistence-round-trip-\(UUID().uuidString)", isDirectory: true)
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("Application Support/carbon"))
        let legacyPairedDevicesURL = root.appendingPathComponent(
            "Application Support/paired-devices.json")
        let initialIdentity = try DeviceIdentity(importingRaw: Data((1...64).map(UInt8.init)))
        let downgradedIdentity = try DeviceIdentity(
            importingRaw: Data((65...128).map(UInt8.init)))
        let initialDevice = PairedDevice(
            deviceID: "phone-initial", label: "Initial Phone",
            staticPublicKey: Data(repeating: 0x31, count: 32), scope: .control,
            pairedAt: markerDate)
        let downgradedDevice = PairedDevice(
            deviceID: "phone-downgrade", label: "Downgraded Phone",
            staticPublicKey: Data(repeating: 0x32, count: 32), scope: .approve,
            pairedAt: markerDate.addingTimeInterval(2))
        let initialMirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-initial"),
            originProjectID: ProjectID(rawValue: "project-initial"),
            hostID: "host-initial", summary: nil, updatedAt: markerDate)
        let downgradedMirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-downgrade"),
            originProjectID: ProjectID(rawValue: "project-downgrade"),
            hostID: "host-downgrade", summary: nil,
            updatedAt: markerDate.addingTimeInterval(2))
        let initialSettings = try HydrangeaLegacySettingsDocument(
            storageMode: .all, diskCapGiB: 32, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true)
        let initialTombstone = CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate, originDeviceID: "device-initial")
        let documents: [HydrangeaPersistenceSourceID: Data] = [
            .sessionAttribution: try canonical([
                HydrangeaLegacySessionAttribution(
                    sessionID: "session-null", originDeviceID: nil),
                HydrangeaLegacySessionAttribution(
                    sessionID: "session-present", originDeviceID: "origin-initial"),
            ]),
            .sessionMirror: try canonical([initialMirror]),
            .settings: try canonical(initialSettings),
            .credentialTombstones: try canonical([initialTombstone]),
            .pairedDevices: try FilePairedDeviceStore.canonicalBytes(
                FilePairedDeviceDocument(devices: [initialDevice], tombstones: [])),
        ]
        let legacyPort = RoundTripLegacyPort(
            documents: documents, pairedDevicesURL: legacyPairedDevicesURL)
        try await legacyPort.materializePairedDevices()
        let runnerAccount = "com.nucleic.host.runner-pool-credential"
        let runnerSentinel = Data("phase-eleven-runner-sentinel".utf8)
        let initialRelay = Data("relay-initial.relay-secret".utf8)
        let legacySecrets = NodeTestVerifiedSecretStore(values: [
            HostIdentityStore.account: initialIdentity.exportRaw(),
            RelayCredentialStore.account: initialRelay,
            runnerAccount: runnerSentinel,
        ])
        let nodeSecrets = NodeTestVerifiedSecretStore()
        let legacyDispatch = InMemoryMeshDispatchStore()
        try await legacyDispatch.enqueueMeshDispatch(MeshDispatchRecord(
            id: "dispatch-seed", projectID: ProjectID(rawValue: "project-initial"),
            message: "Initial dispatch", model: nil, effort: nil, auto: nil,
            createdAt: markerDate))
        let suiteName = "hydrangea-persistence-round-trip-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let unrelatedCarbonURL = paths.durabilityStoreRoot.appendingPathComponent(
            "unrelated-shards/frozen.bin")
        let unrelatedCarbonBytes = Data("unrelated-carbon-bytes".utf8)
        try FileManager.default.createDirectory(
            at: unrelatedCarbonURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try unrelatedCarbonBytes.write(to: unrelatedCarbonURL)
        return RoundTripFixture(
            root: root, paths: paths, legacyPairedDevicesURL: legacyPairedDevicesURL,
            legacyPort: legacyPort, legacySecrets: legacySecrets, nodeSecrets: nodeSecrets,
            legacyDispatch: legacyDispatch, defaults: defaults, suiteName: suiteName,
            markerDate: markerDate, identityGenerator: RoundTripIdentityGenerator(),
            initialIdentityBytes: initialIdentity.exportRaw(),
            initialIdentityFingerprint: initialIdentity.fingerprint,
            downgradedIdentityBytes: downgradedIdentity.exportRaw(),
            downgradedIdentityFingerprint: downgradedIdentity.fingerprint,
            downgradedRelayBytes: Data("relay-downgrade.relay-secret".utf8),
            downgradedDevice: downgradedDevice, downgradedMirror: downgradedMirror,
            unrelatedCarbonURL: unrelatedCarbonURL,
            unrelatedCarbonBytes: unrelatedCarbonBytes,
            runnerAccount: runnerAccount, runnerSentinel: runnerSentinel)
    }

    private func applyDowngradeMutations(to fixture: RoundTripFixture) async throws {
        try await fixture.legacyDispatch.removeMeshDispatch(id: "dispatch-seed")
        try await fixture.legacyDispatch.removeMeshDispatch(id: "dispatch-node")
        try await fixture.legacyDispatch.enqueueMeshDispatch(MeshDispatchRecord(
            id: "dispatch-downgrade", projectID: ProjectID(rawValue: "project-downgrade"),
            message: "Downgraded dispatch", model: "legacy-model", effort: nil,
            auto: false, createdAt: markerDate.addingTimeInterval(2)))
        try await fixture.legacyPort.replaceExternally(try canonical([
            HydrangeaLegacySessionAttribution(
                sessionID: "session-added", originDeviceID: "origin-downgrade"),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-present", originDeviceID: nil),
        ]), for: .sessionAttribution)
        try await fixture.legacyPort.replaceExternally(
            try canonical([fixture.downgradedMirror]), for: .sessionMirror)
        try await fixture.legacyPort.replaceExternally(
            try canonical(HydrangeaLegacySettingsDocument(
                storageMode: nil, diskCapGiB: 64, snapshotSeconds: 90,
                relayAllowed: true, paranoidMode: true)),
            for: .settings)
        try await fixture.legacyPort.replaceExternally(
            try canonical([CredentialTombstone]()), for: .credentialTombstones)
        try await fixture.legacyPort.replaceExternally(
            try FilePairedDeviceStore.canonicalBytes(FilePairedDeviceDocument(
                devices: [fixture.downgradedDevice], tombstones: [])),
            for: .pairedDevices)
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: HostIdentityStore.account,
            data: fixture.downgradedIdentityBytes) == .success)
        #expect(fixture.legacySecrets.writeSecret(
            service: nil, account: RelayCredentialStore.account,
            data: fixture.downgradedRelayBytes) == .success)
    }

    private func exerciseNodeDualWrites(
        _ run: RoundTripRun, fixture: RoundTripFixture
    ) async throws {
        let nodeDispatch = MeshDispatchRecord(
            id: "dispatch-node", projectID: ProjectID(rawValue: "project-node"),
            message: "Node dispatch", model: nil, effort: "high", auto: true,
            createdAt: markerDate.addingTimeInterval(1))
        try await run.gatedDispatch.enqueueMeshDispatch(nodeDispatch)
        try await run.coordinator.setSessionAttribution(
            sessionID: "session-present", originDeviceID: "origin-node")
        let nodeMirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-node"),
            originProjectID: ProjectID(rawValue: "project-node"), hostID: "host-node",
            summary: nil, updatedAt: markerDate.addingTimeInterval(1))
        try await run.coordinator.replaceSessionMirrors([nodeMirror])
        _ = try await run.coordinator.applySettings(HydrangeaSettingsPatch(
            diskCapGiB: 48, snapshotSeconds: 60, relayAllowed: true))
        _ = try await run.coordinator.recordCredentialTombstones([CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate.addingTimeInterval(1),
            originDeviceID: "device-node")])
        #expect(run.runtime.relaySecretStore.writeSecret(
            service: nil, account: RelayCredentialStore.account,
            data: Data("relay-node.relay-secret".utf8)) == .success)
        let paired = await run.coordinator.makePairedDeviceStore {
            InMemoryPairedDeviceStore()
        }
        let nodeDevice = PairedDevice(
            deviceID: "phone-node", label: "Node Phone",
            staticPublicKey: Data(repeating: 0x41, count: 32), scope: .control,
            pairedAt: markerDate.addingTimeInterval(1))
        await paired.upsert(nodeDevice)

        #expect(await fixture.legacyDispatch.snapshot().map(\.id)
            == ["dispatch-node", "dispatch-seed"])
        let attributionBytes = try #require(
            await fixture.legacyPort.readDocument(for: .sessionAttribution))
        #expect(try JSONDecoder().decode(
            [HydrangeaLegacySessionAttribution].self, from: attributionBytes)
            .first(where: { $0.sessionID == "session-present" })?.originDeviceID
            == "origin-node")
        #expect(fixture.legacySecrets.stored(account: RelayCredentialStore.account)
            == Data("relay-node.relay-secret".utf8))
        #expect(try FilePairedDeviceStore.readDocument(
            from: fixture.legacyPairedDevicesURL)?.devices.map(\.deviceID).sorted()
            == ["phone-initial", "phone-node"])
    }

    private func assertExactStates(
        _ statuses: [HydrangeaPersistenceGateSnapshot],
        state: HydrangeaPersistenceGateState
    ) {
        let expected = Set(HydrangeaPersistenceSourceID.allCases)
        #expect(expected.count == 8)
        #expect(statuses.count == expected.count)
        #expect(Set(statuses.map(\.source)) == expected)
        #expect(statuses.allSatisfy { $0.state == state })
        #expect(statuses.allSatisfy { $0.state != .unused })
    }

    private func assertPhaseSevenMarkerShape(_ data: Data) throws {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((object["version"] as? NSNumber)?.intValue == 1)
        let markers = try #require(object["markers"] as? [String: [String: Any]])
        let expected = Set(HydrangeaPersistenceSourceID.allCases.map(\.rawValue))
        #expect(Set(markers.keys) == expected)
        for (source, marker) in markers {
            #expect(marker["source"] as? String == source)
            #expect((marker["version"] as? NSNumber)?.intValue == 1)
            #expect(marker["fingerprint"] is String)
            #expect(marker["recordCount"] is NSNumber)
            #expect(marker["completedAt"] is NSNumber)
            #expect(marker["destinationFingerprint"] is String)
            #expect(marker["byteCount"] is NSNumber)
        }
        #expect((markers[HydrangeaPersistenceSourceID.hostIdentity.rawValue]?["recordCount"]
            as? NSNumber)?.intValue == 1)
        #expect((markers[HydrangeaPersistenceSourceID.relayCredential.rawValue]?["recordCount"]
            as? NSNumber)?.intValue == 1)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("relay-initial.relay-secret"))
        #expect(!text.contains(Data((1...64).map(UInt8.init)).base64EncodedString()))
        for source in HydrangeaPersistenceSourceID.allCases {
            let decoded = try JSONDecoder().decode(
                PhaseSixImportMarker.self,
                from: try JSONSerialization.data(withJSONObject: markers[source.rawValue]!))
            #expect(decoded.source == source.rawValue)
        }
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Persistence/\(name)")
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

private struct RoundTripRun {
    let coordinator: HydrangeaPersistenceCoordinator
    let runtime: HydrangeaPersistenceRuntime
    let markers: HydrangeaImportMarkerStore
    let nodeDispatch: FileMeshDispatchStore
    let gatedDispatch: StartupGatedMeshDispatchStore
    let settingsConsumer: RoundTripSettingsConsumer
}

private struct RoundTripFixture: @unchecked Sendable {
    let root: URL
    let paths: HydrangeaPersistencePaths
    let legacyPairedDevicesURL: URL
    let legacyPort: RoundTripLegacyPort
    let legacySecrets: NodeTestVerifiedSecretStore
    let nodeSecrets: NodeTestVerifiedSecretStore
    let legacyDispatch: InMemoryMeshDispatchStore
    let defaults: UserDefaults
    let suiteName: String
    let markerDate: Date
    let identityGenerator: RoundTripIdentityGenerator
    let initialIdentityBytes: Data
    let initialIdentityFingerprint: String
    let downgradedIdentityBytes: Data
    let downgradedIdentityFingerprint: String
    let downgradedRelayBytes: Data
    let downgradedDevice: PairedDevice
    let downgradedMirror: HydrangeaSessionMirror
    let unrelatedCarbonURL: URL
    let unrelatedCarbonBytes: Data
    let runnerAccount: String
    let runnerSentinel: Data

    func makeRun(markers: HydrangeaImportMarkerStore? = nil) -> RoundTripRun {
        let markers = markers ?? HydrangeaImportMarkerStore(url: paths.importMarkers)
        let nodeDispatch = FileMeshDispatchStore(
            directory: paths.meshDispatchQueue.deletingLastPathComponent())
        let importer = MeshDispatchImporter(
            legacy: legacyDispatch, node: nodeDispatch, markers: markers,
            now: { markerDate })
        let gatedDispatch = StartupGatedMeshDispatchStore(
            store: DualWriteMeshDispatchStore(primary: nodeDispatch, legacy: legacyDispatch))
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, domainName: suiteName),
            legacyPortFactory: { _ in legacyPort },
            legacySecretStore: legacySecrets,
            nodeSecretStore: nodeSecrets,
            persistencePaths: paths,
            legacyPairedDevicesURL: legacyPairedDevicesURL,
            importMarkers: markers,
            identityGenerator: identityGenerator.generate,
            now: { markerDate },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: {
                await importer.importIfNeeded().completed
            }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await gatedDispatch.enablePersistenceServing() },
                disable: { await gatedDispatch.disablePersistenceServing() },
                isEnabled: { await gatedDispatch.isPersistenceServingEnabled() }))
        let settingsConsumer = RoundTripSettingsConsumer()
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: runtime,
            settingsConsumer: { snapshot in await settingsConsumer.record(snapshot) },
            now: { markerDate })
        return RoundTripRun(
            coordinator: coordinator, runtime: runtime, markers: markers,
            nodeDispatch: nodeDispatch, gatedDispatch: gatedDispatch,
            settingsConsumer: settingsConsumer)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

private actor RoundTripLegacyPort: HydrangeaLegacyPersistencePort {
    private var documents: [HydrangeaPersistenceSourceID: Data]
    private let pairedDevicesURL: URL

    init(documents: [HydrangeaPersistenceSourceID: Data], pairedDevicesURL: URL) {
        self.documents = documents
        self.pairedDevicesURL = pairedDevicesURL
    }

    func materializePairedDevices() throws {
        if let data = documents[.pairedDevices] {
            try writePairedDevices(data)
        }
    }

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        if source == .pairedDevices {
            return try FilePairedDeviceStore.readDocument(from: pairedDevicesURL)
                .map(FilePairedDeviceStore.canonicalBytes)
        }
        return documents[source]
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        if source == .pairedDevices {
            if let document { try writePairedDevices(document) }
            else { try FilePairedDeviceStore.removeDocument(at: pairedDevicesURL) }
            documents[source] = document
            return
        }
        documents[source] = document
    }

    func replaceExternally(_ document: Data?, for source: HydrangeaPersistenceSourceID) throws {
        if source == .pairedDevices {
            if let document { try writePairedDevices(document) }
            else { try FilePairedDeviceStore.removeDocument(at: pairedDevicesURL) }
        }
        documents[source] = document
    }

    private func writePairedDevices(_ data: Data) throws {
        try FilePairedDeviceStore.writeDocument(
            FilePairedDeviceStore.decodeDocument(data), to: pairedDevicesURL)
    }
}

private actor RoundTripSettingsConsumer {
    private(set) var snapshots: [HydrangeaSettingsSnapshot] = []
    var count: Int { snapshots.count }
    func record(_ snapshot: HydrangeaSettingsSnapshot) { snapshots.append(snapshot) }
}

private final class RoundTripIdentityGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var generated = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return generated
    }

    func generate() -> DeviceIdentity {
        lock.lock()
        generated += 1
        lock.unlock()
        return DeviceIdentity()
    }
}

/// Shared with the gate suites (`HydrangeaPersistenceGate*`): the shipped Phase-6 marker shape.
struct PhaseSixImportMarker: Codable, Equatable {
    let source: String
    let version: Int
    let fingerprint: String
    let recordCount: Int
    let completedAt: Date

    static let dispatchSeed = PhaseSixImportMarker(
        source: "grdb.mesh_dispatch.v28", version: 1,
        fingerprint: "phase-six-dispatch", recordCount: 1,
        completedAt: Date(timeIntervalSince1970: 1_700_000_000))
}

/// Shared with the gate suites (`HydrangeaPersistenceGate*`): the shipped Phase-6 marker store,
/// including its sticky load-failure write path.
final class PhaseSixImportMarkerStore {
    private struct Envelope: Codable {
        var version: Int
        var markers: [String: PhaseSixImportMarker]
    }

    private enum LoadError: Error {
        case unsupportedVersion(Int)
        case unreadable(String)
    }

    private let url: URL
    private var markers: [String: PhaseSixImportMarker]
    private var loadFailure: (any Error)?

    init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else {
            markers = [:]
            loadFailure = nil
            return
        }
        do {
            let envelope = try JSONDecoder().decode(
                Envelope.self, from: Data(contentsOf: url))
            guard envelope.version == 1 else {
                markers = [:]
                loadFailure = LoadError.unsupportedVersion(envelope.version)
                return
            }
            markers = envelope.markers
            loadFailure = nil
        } catch {
            markers = [:]
            loadFailure = LoadError.unreadable(String(describing: error))
        }
    }

    func marker(for source: String) -> PhaseSixImportMarker? {
        guard loadFailure == nil else { return nil }
        return markers[source]
    }

    func write(_ marker: PhaseSixImportMarker) throws {
        if let loadFailure { throw loadFailure }
        markers[marker.source] = marker
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Envelope(version: 1, markers: markers))
            .write(to: url, options: .atomic)
    }
}
