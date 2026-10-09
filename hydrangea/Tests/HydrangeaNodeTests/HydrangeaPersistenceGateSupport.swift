import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// Every spelling here is persistent ABI (§6.2, §7.1): the literals are deliberately NOT derived
/// from the production constants, so a rename of a constant cannot silently move the data.
enum GateFrozen {
    static let sourceIDs: [HydrangeaPersistenceSourceID: String] = [
        .meshDispatch: "grdb.mesh_dispatch.v28",
        .sessionAttribution: "grdb.session.covalence_origin_device_id.v30",
        .sessionMirror: "userdefaults.nucleic.covalenceSessionMirror.v1",
        .settings: "userdefaults.nucleic.carbon.settings.v1",
        .credentialTombstones: "userdefaults.nucleic.credentialTombstones.v1",
        .pairedDevices: "file.paired-devices.v1",
        .hostIdentity: "secret.com.nucleic.host.identity.v1",
        .relayCredential: "secret.com.nucleic.host.relay-credential.v1",
    ]
    static let mirrorKey = "nucleic.covalenceSessionMirror"
    static let tombstoneKey = "nucleic.credentialTombstones"
    static let storageModeKey = "nucleic.carbon.storageMode"
    static let diskCapKey = "nucleic.carbon.diskCapGiB"
    static let snapshotSecondsKey = "nucleic.carbon.snapshotSeconds"
    static let relayAllowedKey = "nucleic.carbon.relayAllowed"
    static let paranoidModeKey = "nucleic.carbon.paranoidMode"
    static let identityAccount = "com.nucleic.host.identity"
    static let relayAccount = "com.nucleic.host.relay-credential"
    /// Phase 11 owns this item; Phase 7 must leave it byte-unchanged and unmarked.
    static let runnerAccount = "com.nucleic.host.runner-pool-credential"
}

enum GateFault: Error, Equatable {
    case injectedReadFailure(HydrangeaPersistenceSourceID)
    case injectedDispatchReadFailure
}

/// The values every gate scenario seeds into the "old binary" and later swaps in as a downgraded
/// build's changes. Identities are fixed so fingerprints are deterministic.
struct GateSeed {
    let markerDate = Date(timeIntervalSince1970: 1_800_000_077)
    let identityA = try! DeviceIdentity(importingRaw: Data((1...64).map(UInt8.init)))
    let identityB = try! DeviceIdentity(importingRaw: Data((65...128).map(UInt8.init)))
    let relayA = Data("relay-initial.relay-secret".utf8)
    let relayB = Data("relay-downgrade.relay-secret".utf8)
    let relayNode = Data("relay-node.relay-secret".utf8)
    let runnerSentinel = Data("phase-eleven-runner-sentinel".utf8)
    let unrelatedCarbonBytes = Data("unrelated-carbon-bytes".utf8)

    func device(_ id: String, key: UInt8, scope: DeviceScope, offset: TimeInterval) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: key, count: 32),
            scope: scope, pairedAt: markerDate.addingTimeInterval(offset))
    }

    func mirror(_ id: String, offset: TimeInterval) -> HydrangeaSessionMirror {
        HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "mirror-\(id)"),
            originProjectID: ProjectID(rawValue: "project-\(id)"), hostID: "host-\(id)",
            summary: nil, updatedAt: markerDate.addingTimeInterval(offset))
    }

    func tombstone(_ id: String, offset: TimeInterval) -> CredentialTombstone {
        CredentialTombstone(
            kind: .codexAuth, deletedAt: markerDate.addingTimeInterval(offset),
            originDeviceID: "device-\(id)")
    }

    func dispatch(_ id: String, offset: TimeInterval) -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: "dispatch-\(id)", projectID: ProjectID(rawValue: "project-\(id)"),
            message: "Dispatch \(id)", model: nil, effort: nil, auto: nil,
            createdAt: markerDate.addingTimeInterval(offset))
    }
}

/// Rollback media with the *real* representations wherever Linux has them: a real `UserDefaults`
/// persistent domain under the literal frozen keys, and the real paired-devices file. The GRDB
/// session column is held as the canonical document (the real-GRDB leg is Darwin's
/// `HydrangeaPersistenceGRDBRoundTripTests`).
actor GateRealMediaLegacyPort: HydrangeaLegacyPersistencePort {
    private let defaults: HydrangeaVerifyingUserDefaults
    private let settings: HydrangeaLegacySettingsReader
    private let pairedDevicesURL: URL
    private var attribution: Data?
    private var failingReads: Set<HydrangeaPersistenceSourceID> = []

    init(
        defaults: HydrangeaVerifyingUserDefaults, pairedDevicesURL: URL, attribution: Data?
    ) {
        self.defaults = defaults
        self.settings = HydrangeaLegacySettingsReader(defaults: defaults)
        self.pairedDevicesURL = pairedDevicesURL
        self.attribution = attribution
    }

    func failReads(for source: HydrangeaPersistenceSourceID) { failingReads.insert(source) }
    func allowReads(for source: HydrangeaPersistenceSourceID) { failingReads.remove(source) }

    /// What a downgraded build does to the GRDB column.
    func replaceAttributionExternally(_ document: Data?) { attribution = document }

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        if failingReads.contains(source) { throw GateFault.injectedReadFailure(source) }
        switch source {
        case .sessionAttribution:
            return attribution
        case .sessionMirror:
            return try defaults.data(forKey: GateFrozen.mirrorKey)
        case .settings:
            return try canonical(settings.read())
        case .credentialTombstones:
            return try defaults.data(forKey: GateFrozen.tombstoneKey)
        case .pairedDevices:
            return try FilePairedDeviceStore.readDocument(from: pairedDevicesURL)
                .map(FilePairedDeviceStore.canonicalBytes)
        case .meshDispatch, .hostIdentity, .relayCredential:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        switch source {
        case .sessionAttribution:
            attribution = document
        case .sessionMirror:
            if let document {
                _ = try JSONDecoder().decode([HydrangeaSessionMirror].self, from: document)
                try defaults.set(document, forKey: GateFrozen.mirrorKey)
            } else {
                try defaults.removeObject(forKey: GateFrozen.mirrorKey)
            }
        case .settings:
            let values = try document.map {
                try JSONDecoder().decode(HydrangeaLegacySettingsDocument.self, from: $0)
            } ?? HydrangeaLegacySettingsDocument(
                storageMode: nil, diskCapGiB: nil, snapshotSeconds: nil,
                relayAllowed: nil, paranoidMode: nil)
            try settings.replace(with: values)
        case .credentialTombstones:
            if let document {
                _ = try JSONDecoder().decode([CredentialTombstone].self, from: document)
                try defaults.set(document, forKey: GateFrozen.tombstoneKey)
            } else {
                try defaults.removeObject(forKey: GateFrozen.tombstoneKey)
            }
        case .pairedDevices:
            if let document {
                try FilePairedDeviceStore.writeDocument(
                    FilePairedDeviceStore.decodeDocument(document), to: pairedDevicesURL)
            } else {
                try FilePairedDeviceStore.removeDocument(at: pairedDevicesURL)
            }
        case .meshDispatch, .hostIdentity, .relayCredential:
            throw HydrangeaPersistenceError.notPrepared([source])
        }
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

/// The legacy GRDB dispatch table with an injectable read fault.
actor GateFaultableDispatchStore: MeshDispatchPersisting {
    private let base = InMemoryMeshDispatchStore()
    private var failReads = false

    func setFailReads(_ value: Bool) { failReads = value }
    func snapshot() async -> [MeshDispatchRecord] { await base.snapshot() }

    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        try await base.enqueueMeshDispatch(record)
    }

    func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        if failReads { throw GateFault.injectedDispatchReadFailure }
        return try await base.queuedMeshDispatches()
    }

    func removeMeshDispatch(id: String) async throws {
        try await base.removeMeshDispatch(id: id)
    }

    func removeMeshDispatches(projectID: ProjectID) async throws {
        try await base.removeMeshDispatches(projectID: projectID)
    }
}

/// A secret-store wrapper with per-account read faults over any backing medium.
final class GateFaultableSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let base: any VerifiedSecretStore
    private let lock = NSLock()
    private var failingReads: Set<String> = []

    init(base: any VerifiedSecretStore) { self.base = base }

    func failReads(for account: String) {
        lock.lock()
        failingReads.insert(account)
        lock.unlock()
    }

    func clearFaults() {
        lock.lock()
        failingReads = []
        lock.unlock()
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        let failing = failingReads.contains(account)
        lock.unlock()
        if failing {
            return .failure(SecretStoreFailure(operation: .read, message: "injected read denial"))
        }
        return base.readSecret(service: service, account: account)
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        base.writeSecret(service: service, account: account, data: data)
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        base.removeSecret(service: service, account: account)
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }

    func stored(account: String) -> Data? { get(service: nil, account: account) }
}

/// Linux's real secret medium is the 0600-file store; Darwin's real medium is the Keychain, which
/// `HydrangeaPersistenceGRDBRoundTripTests` drives. The Darwin build of this twin therefore uses
/// the in-memory medium and says so.
func makeGateSecretStore(directory: URL) -> any VerifiedSecretStore {
    #if canImport(Security)
    return NodeTestVerifiedSecretStore()
    #else
    return FileSecretStore(baseDirectory: directory)
    #endif
}

final class GateIdentityGenerator: @unchecked Sendable {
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

struct GateRun {
    let coordinator: HydrangeaPersistenceCoordinator
    let runtime: HydrangeaPersistenceRuntime
    let markers: HydrangeaImportMarkerStore
    let nodeDispatch: FileMeshDispatchStore
    let gatedDispatch: StartupGatedMeshDispatchStore
}

/// A Phase-6-shaped seeded install whose rollback media are the real Linux representations.
/// Every seed is written by the *old binary's* own store types, not by the node.
struct GateRealMediaFixture: @unchecked Sendable {
    let seed = GateSeed()
    let root: URL
    let paths: HydrangeaPersistencePaths
    let legacyPairedDevicesURL: URL
    let defaults: UserDefaults
    let suiteName: String
    let port: GateRealMediaLegacyPort
    let legacyDispatch: GateFaultableDispatchStore
    let legacySecrets: GateFaultableSecretStore
    let nodeSecrets: GateFaultableSecretStore
    let generator = GateIdentityGenerator()
    let unrelatedCarbonURL: URL

    static func make(seedPhaseSixMarker: Bool = true) async throws -> GateRealMediaFixture {
        let seed = GateSeed()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-persistence-gate-\(UUID().uuidString)", isDirectory: true)
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: root.appendingPathComponent("Application Support/carbon"))
        let pairedURL = root.appendingPathComponent("Application Support/paired-devices.json")
        try FileManager.default.createDirectory(
            at: pairedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let suiteName = "hydrangea-persistence-gate-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let verifying = HydrangeaVerifyingUserDefaults(defaults: defaults, domainName: suiteName)

        // Old binary: session mirror, credential tombstones, five settings keys, paired devices.
        HydrangeaSessionMirrorStore(defaults: defaults).replaceAll([
            seed.mirror("initial", offset: 0),
        ])
        CredentialTombstoneStore(defaults: defaults).record([seed.tombstone("initial", offset: 0)])
        defaults.set(HydrangeaStorageMode.all.rawValue, forKey: GateFrozen.storageModeKey)
        defaults.set(32, forKey: GateFrozen.diskCapKey)
        defaults.set(45, forKey: GateFrozen.snapshotSecondsKey)
        defaults.set(false, forKey: GateFrozen.relayAllowedKey)
        defaults.set(true, forKey: GateFrozen.paranoidModeKey)
        _ = defaults.synchronize()
        await FilePairedDeviceStore(url: pairedURL).upsert(
            seed.device("phone-initial", key: 0x31, scope: .control, offset: 0))

        let legacySecrets = GateFaultableSecretStore(
            base: makeGateSecretStore(directory: root.appendingPathComponent("legacy-secrets")))
        let nodeSecrets = GateFaultableSecretStore(
            base: makeGateSecretStore(directory: root.appendingPathComponent("node-secrets")))
        #expect(legacySecrets.writeSecret(
            service: nil, account: GateFrozen.identityAccount,
            data: seed.identityA.exportRaw()) == .success)
        #expect(legacySecrets.writeSecret(
            service: nil, account: GateFrozen.relayAccount, data: seed.relayA) == .success)
        #expect(legacySecrets.writeSecret(
            service: nil, account: GateFrozen.runnerAccount, data: seed.runnerSentinel) == .success)

        let legacyDispatch = GateFaultableDispatchStore()
        try await legacyDispatch.enqueueMeshDispatch(seed.dispatch("seed", offset: 0))

        let unrelated = paths.durabilityStoreRoot.appendingPathComponent(
            "unrelated-shards/frozen.bin")
        try FileManager.default.createDirectory(
            at: unrelated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try seed.unrelatedCarbonBytes.write(to: unrelated)

        if seedPhaseSixMarker {
            try FileManager.default.createDirectory(
                at: paths.importMarkers.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data(contentsOf: gateFixtureURL("phase6-import-markers.json"))
                .write(to: paths.importMarkers)
        }
        let seededAttribution = try gateCanonical([
            HydrangeaLegacySessionAttribution(sessionID: "session-null", originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-present", originDeviceID: "origin-initial"),
        ])
        return GateRealMediaFixture(
            root: root, paths: paths, legacyPairedDevicesURL: pairedURL, defaults: defaults,
            suiteName: suiteName,
            port: GateRealMediaLegacyPort(
                defaults: verifying, pairedDevicesURL: pairedURL, attribution: seededAttribution),
            legacyDispatch: legacyDispatch, legacySecrets: legacySecrets,
            nodeSecrets: nodeSecrets, unrelatedCarbonURL: unrelated)
    }

    func makeRun(markers: HydrangeaImportMarkerStore? = nil) -> GateRun {
        let markers = markers ?? HydrangeaImportMarkerStore(url: paths.importMarkers)
        let nodeDispatch = FileMeshDispatchStore(
            directory: paths.meshDispatchQueue.deletingLastPathComponent())
        let date = seed.markerDate
        let importer = MeshDispatchImporter(
            legacy: legacyDispatch, node: nodeDispatch, markers: markers, now: { date })
        let gatedDispatch = StartupGatedMeshDispatchStore(
            store: DualWriteMeshDispatchStore(primary: nodeDispatch, legacy: legacyDispatch))
        let port = port
        let runtime = HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, domainName: suiteName),
            legacyPortFactory: { _ in port },
            legacySecretStore: legacySecrets,
            nodeSecretStore: nodeSecrets,
            persistencePaths: paths,
            legacyPairedDevicesURL: legacyPairedDevicesURL,
            importMarkers: markers,
            identityGenerator: generator.generate,
            now: { date },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: {
                await importer.importIfNeeded().completed
            }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await gatedDispatch.enablePersistenceServing() },
                disable: { await gatedDispatch.disablePersistenceServing() },
                isEnabled: { await gatedDispatch.isPersistenceServingEnabled() }))
        return GateRun(
            coordinator: HydrangeaPersistenceCoordinator(runtime: runtime, now: { date }),
            runtime: runtime, markers: markers, nodeDispatch: nodeDispatch,
            gatedDispatch: gatedDispatch)
    }

    /// The raw persistent domain, read the way the old binary's `@AppStorage` would.
    func rawDomain() -> [String: Any] {
        _ = defaults.synchronize()
        return defaults.persistentDomain(forName: suiteName) ?? [:]
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

func gateFixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Persistence/\(name)")
}

func gateCanonical<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}

/// §6.3: "requires every one `verified` — no `unused`, missing or extra source".
func gateAssertEightVerified(
    _ statuses: [HydrangeaPersistenceGateSnapshot],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let expected = Set(HydrangeaPersistenceSourceID.allCases)
    #expect(expected.count == 8, sourceLocation: sourceLocation)
    #expect(statuses.count == 8, sourceLocation: sourceLocation)
    #expect(Set(statuses.map(\.source)) == expected, sourceLocation: sourceLocation)
    #expect(statuses.allSatisfy { $0.state == .verified }, sourceLocation: sourceLocation)
}

/// The marker file must be a complete envelope v1: exactly the eight frozen source IDs, `version`
/// 1 everywhere, and no secret material.
func gateAssertCompleteEnvelope(
    at url: URL, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let data = try Data(contentsOf: url)
    let object = try #require(
        try JSONSerialization.jsonObject(with: data) as? [String: Any],
        sourceLocation: sourceLocation)
    #expect(Set(object.keys) == ["version", "markers"], sourceLocation: sourceLocation)
    #expect((object["version"] as? NSNumber)?.intValue == 1, sourceLocation: sourceLocation)
    let markers = try #require(
        object["markers"] as? [String: [String: Any]], sourceLocation: sourceLocation)
    #expect(
        Set(markers.keys) == Set(GateFrozen.sourceIDs.values), sourceLocation: sourceLocation)
    for (source, marker) in markers {
        #expect(marker["source"] as? String == source, sourceLocation: sourceLocation)
        #expect((marker["version"] as? NSNumber)?.intValue == 1, sourceLocation: sourceLocation)
        #expect(
            Set(marker.keys) == [
                "source", "version", "fingerprint", "recordCount", "completedAt",
                "destinationFingerprint", "byteCount",
            ], sourceLocation: sourceLocation)
    }
    for single in [GateFrozen.sourceIDs[.hostIdentity]!, GateFrozen.sourceIDs[.relayCredential]!] {
        #expect(
            (markers[single]?["recordCount"] as? NSNumber)?.intValue == 1,
            sourceLocation: sourceLocation)
    }
    let seed = GateSeed()
    let text = try #require(String(data: data, encoding: .utf8), sourceLocation: sourceLocation)
    for secret in [seed.identityA, seed.identityB] {
        #expect(
            !text.contains(secret.exportRaw().base64EncodedString()),
            sourceLocation: sourceLocation)
    }
    for secret in [seed.relayA, seed.relayB, seed.relayNode] {
        #expect(
            !text.contains(String(decoding: secret, as: UTF8.self)),
            sourceLocation: sourceLocation)
    }
}

/// §6.3: "Both upgrade legs compare the imported host-key raw bytes and public-key fingerprint
/// with the current legacy source and require zero generator calls."
func gateAssertHostKey(
    _ fixture: GateRealMediaFixture, expected: DeviceIdentity, leg: String,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let legacy = try #require(
        fixture.legacySecrets.stored(account: GateFrozen.identityAccount),
        sourceLocation: sourceLocation)
    let node = try #require(
        fixture.nodeSecrets.stored(account: GateFrozen.identityAccount),
        sourceLocation: sourceLocation)
    #expect(
        node == legacy, "\(leg): imported host key differs from the current legacy source",
        sourceLocation: sourceLocation)
    #expect(legacy == expected.exportRaw(), "\(leg): legacy host key moved",
        sourceLocation: sourceLocation)
    #expect(
        try DeviceIdentity(importingRaw: node).fingerprint == expected.fingerprint,
        "\(leg): node fingerprint", sourceLocation: sourceLocation)
    #expect(
        try DeviceIdentity(importingRaw: legacy).fingerprint == expected.fingerprint,
        "\(leg): legacy fingerprint", sourceLocation: sourceLocation)
    // The shipped loader every old and new consumer uses resolves the same identity.
    #expect(
        try HostIdentityStore.load(from: fixture.legacySecrets).fingerprint
            == expected.fingerprint, sourceLocation: sourceLocation)
    #expect(
        try HostIdentityStore.load(from: fixture.nodeSecrets).fingerprint
            == expected.fingerprint, sourceLocation: sourceLocation)
    #expect(
        fixture.generator.count == 0, "\(leg): a replacement identity was generated",
        sourceLocation: sourceLocation)
}

/// §6.3: "The Phase-11 runner credential and unrelated `carbon/` bytes are hash/byte sentinels
/// and must remain unchanged across the round trip."
func gateAssertSentinels(
    _ fixture: GateRealMediaFixture, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    #expect(
        fixture.legacySecrets.stored(account: GateFrozen.runnerAccount)
            == fixture.seed.runnerSentinel, sourceLocation: sourceLocation)
    #expect(
        fixture.nodeSecrets.stored(account: GateFrozen.runnerAccount) == nil,
        "the deferred runner-pool credential must not be copied", sourceLocation: sourceLocation)
    #expect(
        try Data(contentsOf: fixture.unrelatedCarbonURL) == fixture.seed.unrelatedCarbonBytes,
        sourceLocation: sourceLocation)
    #expect(
        !FileManager.default.fileExists(atPath: fixture.paths.rollbackJournal.path),
        sourceLocation: sourceLocation)
}
