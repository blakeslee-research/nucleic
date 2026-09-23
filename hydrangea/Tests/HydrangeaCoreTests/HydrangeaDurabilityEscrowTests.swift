import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The portable half of slice-4 §8.4 leg 1: a runner's custody recovery is the durable aggregate
/// on disk and nothing else. Nothing here needs a platform key service, so it runs on Linux, where
/// there is no Keychain to fall back to — which is exactly the configuration under test.
@Suite("Hydrangea durability escrow — portable runner recovery", .serialized)
struct HydrangeaDurabilityEscrowTests {
    private let projectA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let projectB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private let foreign = UUID(uuidString: "00000000-0000-0000-0000-0000000000F0")!
    private let producer = "MAC-PRODUCER"

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-escrow-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func aggregateURL(_ home: URL) -> URL {
        home.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
    }

    private func bundle(
        revision: UInt64,
        revisedAt: TimeInterval,
        projects: [HydrangeaProjectKeyBundle.Project]
    ) -> HydrangeaProjectKeyBundle {
        HydrangeaProjectKeyBundle(
            producerDeviceID: producer,
            producerRevision: revision,
            revisedAt: Date(timeIntervalSinceReferenceDate: revisedAt),
            projects: projects)
    }

    private func project(
        _ uuid: UUID,
        _ generations: [(UInt64, UInt8)],
        active: UInt64,
        revisedAt: TimeInterval,
        revokedThrough: UInt64? = nil
    ) -> HydrangeaProjectKeyBundle.Project {
        HydrangeaProjectKeyBundle.Project(
            projectUUID: uuid,
            generations: generations.map {
                .init(generation: $0.0, keyBytes: Data(repeating: $0.1, count: 32))
            },
            activeGeneration: active,
            revisedAt: Date(timeIntervalSinceReferenceDate: revisedAt),
            revokedThroughGeneration: revokedThrough,
            revokedAt: revokedThrough.map { _ in
                Date(timeIntervalSinceReferenceDate: revisedAt)
            })
    }

    @discardableResult
    private func land(
        _ bundle: HydrangeaProjectKeyBundle, into store: HydrangeaRunnerProjectKeyStore
    ) throws -> HydrangeaProjectKeyMergeOutcome {
        try store.merge(
            bundle,
            outerUpdatedAt: bundle.revisedAt,
            authenticatedProducerDeviceID: bundle.producerDeviceID)
    }

    /// The production shape of the runner recovery closure (`RunnerCredentialVault.projectKey`,
    /// and through it the `#else` seam): a read of the aggregate, adapted to a `ProjectKey`.
    ///
    /// `escrows` is the `ensureKey` tripwire. `ensureKey` is the one custody path that mints a key
    /// and hands it to the escrow closure, so an escrow call on a device whose only key source is
    /// the aggregate means custody generated something the fleet cannot open. The tests below
    /// assert it stays at zero; the seam's own escrow really is nil in production, and the node
    /// suite asserts that separately.
    private final class RecoverySentinel: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls = 0
        private(set) var escrows = 0

        func recover(
            _ store: HydrangeaRunnerProjectKeyStore, _ uuid: UUID, _ generation: UInt64
        ) -> HydrangeaCrypto.ProjectKey? {
            lock.lock()
            calls += 1
            lock.unlock()
            guard let bytes = store.keyBytes(projectUUID: uuid, generation: generation) else {
                return nil
            }
            return try? HydrangeaCrypto.ProjectKey(bytes: bytes)
        }

        func noteEscrow() {
            lock.lock()
            escrows += 1
            lock.unlock()
        }
    }

    private func custody(
        root: URL, store: HydrangeaRunnerProjectKeyStore, sentinel: RecoverySentinel
    ) -> HydrangeaKeyCustody {
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, escrow: { _, _ in sentinel.noteEscrow() })
        // The generation-aware escrow half stays nil, exactly as the `#else` seam leaves it: a
        // device that receives keys must not acquire the ability to write them anywhere.
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                sentinel.recover(store, uuid, generation)
            })
        return custody
    }

    @Test("A landed aggregate survives reconstruction and answers custody per exact generation")
    func recoversLandedGenerationsAfterReload() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()

        try land(
            bundle(
                revision: 1, revisedAt: 100,
                projects: [
                    project(projectA, [(1, 0xA1), (2, 0xA2)], active: 2, revisedAt: 100),
                    project(projectB, [(1, 0xB1)], active: 1, revisedAt: 100),
                ]),
            into: HydrangeaRunnerProjectKeyStore(home: home))

        // Boot reload: a brand-new store over the same HOME, as a restarted daemon builds one.
        let rebooted = HydrangeaRunnerProjectKeyStore(home: home)
        let custody = custody(root: root, store: rebooted, sentinel: sentinel)

        #expect(custody.key(for: projectA, generation: 1)?.bytes
            == Data(repeating: 0xA1, count: 32))
        #expect(custody.key(for: projectA, generation: 2)?.bytes
            == Data(repeating: 0xA2, count: 32))
        #expect(custody.key(for: projectB)?.bytes == Data(repeating: 0xB1, count: 32))
        #expect(sentinel.escrows == 0)

        // A generation nobody sealed, and a project nobody sealed, are both nil — custody never
        // substitutes the active generation and never mints for a foreign project.
        #expect(custody.key(for: projectA, generation: 3) == nil)
        #expect(custody.key(for: foreign, generation: 1) == nil)
        #expect(sentinel.escrows == 0)
        let keyFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("keys").path)) ?? []
        #expect(!keyFiles.contains { $0.hasPrefix(foreign.uuidString) })
    }

    @Test("A missing aggregate recovers nothing")
    func missingAggregateRecoversNothing() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()
        let custody = custody(
            root: root, store: HydrangeaRunnerProjectKeyStore(home: home), sentinel: sentinel)

        #expect(custody.key(for: projectA, generation: 1) == nil)
        #expect(sentinel.calls == 1)
        #expect(sentinel.escrows == 0)
    }

    @Test("A corrupt aggregate fails closed rather than half-reading")
    func corruptAggregateRecoversNothing() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()

        try land(
            bundle(
                revision: 1, revisedAt: 100,
                projects: [project(projectA, [(1, 0xA1)], active: 1, revisedAt: 100)]),
            into: HydrangeaRunnerProjectKeyStore(home: home))
        // Truncated JSON: decodable-looking prefix, not the canonical bytes. The store's
        // canonical-bytes check is what makes this unreadable rather than partially trusted.
        try Data("{\"v\":1,\"aggregateRevision\":1".utf8).write(to: aggregateURL(home))

        let custody = custody(
            root: root, store: HydrangeaRunnerProjectKeyStore(home: home), sentinel: sentinel)
        #expect(custody.key(for: projectA, generation: 1) == nil)
        #expect(sentinel.escrows == 0)
    }

    @Test("A revoked generation stops answering, and purging clears cache and file together")
    func revokedGenerationStopsAnsweringAndPurges() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()
        let store = HydrangeaRunnerProjectKeyStore(home: home)

        try land(
            bundle(
                revision: 1, revisedAt: 100,
                projects: [
                    project(projectA, [(1, 0xA1), (2, 0xA2)], active: 2, revisedAt: 100)
                ]),
            into: store)
        let custody = custody(root: root, store: store, sentinel: sentinel)
        // Read generation 1 first, so it is both cached in memory and persisted to a
        // generation-qualified file — the state a purge actually has to defeat.
        #expect(custody.key(for: projectA, generation: 1) != nil)
        #expect(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("keys/\(projectA.uuidString).key").path))

        let revoke = try land(
            bundle(
                revision: 2, revisedAt: 200,
                projects: [
                    project(
                        projectA, [(2, 0xA2)], active: 2, revisedAt: 200, revokedThrough: 1)
                ]),
            into: store)
        #expect(revoke.changed)
        #expect(revoke.removed == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        ])
        #expect(store.keyBytes(projectUUID: projectA, generation: 1) == nil)

        // Without the purge the cached copy — and then the file — would keep answering.
        #expect(custody.key(for: projectA, generation: 1) != nil)
        #expect(try custody.purgeKey(projectUUID: projectA, generation: 1))
        #expect(custody.key(for: projectA, generation: 1) == nil)
        #expect(!FileManager.default.fileExists(
            atPath: root.appendingPathComponent("keys/\(projectA.uuidString).key").path))
        // The surviving generation is untouched by its predecessor's revoke.
        #expect(custody.key(for: projectA, generation: 2)?.bytes
            == Data(repeating: 0xA2, count: 32))
        #expect(sentinel.escrows == 0)
    }

    @Test("Purging through a generation and purging everything both clear disk")
    func purgeThroughGenerationAndPurgeAll() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()
        let store = HydrangeaRunnerProjectKeyStore(home: home)

        try land(
            bundle(
                revision: 1, revisedAt: 100,
                projects: [
                    project(projectA, [(1, 0xA1), (2, 0xA2), (3, 0xA3)], active: 3,
                            revisedAt: 100),
                    project(projectB, [(1, 0xB1)], active: 1, revisedAt: 100),
                ]),
            into: store)
        let custody = custody(root: root, store: store, sentinel: sentinel)
        for generation in UInt64(1)...3 {
            #expect(custody.key(for: projectA, generation: generation) != nil)
        }
        #expect(custody.key(for: projectB, generation: 1) != nil)

        #expect(try custody.purgeKeys(projectUUID: projectA, throughGeneration: 2))
        let keysDir = root.appendingPathComponent("keys")
        var remaining = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: keysDir.path)) ?? [])
        #expect(!remaining.contains("\(projectA.uuidString).key"))
        #expect(!remaining.contains("\(projectA.uuidString).g2.key"))
        #expect(remaining.contains("\(projectA.uuidString).g3.key"))
        #expect(remaining.contains("\(projectB.uuidString).key"))

        // Leaving the mesh: nothing at all is left behind, in memory or on disk.
        #expect(try custody.purgeAllKeys())
        remaining = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: keysDir.path)) ?? [])
        #expect(remaining.isEmpty)
        #expect(try store.removeAll())
        #expect(custody.key(for: projectA, generation: 3) == nil)
        #expect(custody.key(for: projectB, generation: 1) == nil)
        #expect(sentinel.escrows == 0)
    }

    /// The runner binding, applied to a real service's custody exactly as the durability factory
    /// applies it, and then asked the two questions the service's own key gate asks.
    ///
    /// `custodyKeyEnsured` is the only place in the tree that calls `ensureKey`, and it picks its
    /// verb from `canMintProjectKeys`. Binding the seam's answer onto custody is what makes the
    /// refusal structural rather than a convention every future producer path has to remember: a
    /// caller that reaches the mint branch anyway gets a thrown `mintNotPermitted`, not a random
    /// key. `HydrangeaServiceTests.aRecoverOnlyRunnerProducesNothingForARevokedProject` drives the
    /// same binding end to end through a real producer tick.
    @MainActor
    @Test("A service wired to the runner seam reads its keys and mints none")
    func serviceOnTheRunnerSeamNeverMints() throws {
        let home = try temporaryHome()
        let root = try temporaryHome()
        let sentinel = RecoverySentinel()
        let store = HydrangeaRunnerProjectKeyStore(home: home)

        try land(
            bundle(
                revision: 1, revisedAt: 100,
                projects: [project(projectA, [(1, 0xA1)], active: 1, revisedAt: 100)]),
            into: store)

        // `HydrangeaDurabilityRuntimeFactory.live`'s runner arm: nil escrow closures on the way in,
        // the vault read bound after construction, and mint authority taken from the seam — which
        // answers false precisely because it has no escrow to put a minted key into.
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, escrow: nil, recover: { [sentinel] uuid in
                sentinel.recover(store, uuid, 1)
            }, ownerDeviceID: { "runner-B" })
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { [sentinel] uuid, generation in
                sentinel.recover(store, uuid, generation)
            })
        service.custody.bindMintAuthority(canMintProjectKeys: false)
        #expect(!service.custody.canMintProjectKeys)

        // The read branch answers for the generation this device was actually given.
        #expect(try service.custody.requireExistingKey(for: projectA, generation: 1).bytes
            == Data(repeating: 0xA1, count: 32))
        // The mint branch is refused even for that same held project: "ensure" is a producer's
        // verb, and a recover-only runtime reaching it is a bug at the call site.
        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: projectA, generation: 1)) {
            try service.custody.ensureKey(for: projectA)
        }
        // And for a project nobody sealed to this device — the finding's actual shape — the read
        // branch is a loud absence rather than a fresh key.
        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: foreign, generation: 1)) {
            try service.custody.requireExistingKey(for: foreign, generation: 1)
        }
        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: foreign, generation: 1)) {
            try service.custody.ensureKey(for: foreign)
        }

        #expect(sentinel.escrows == 0)
        let keyFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("keys").path)) ?? []
        #expect(!keyFiles.contains { $0.hasPrefix(foreign.uuidString) })
        #expect(keyFiles.contains("\(projectA.uuidString).key"))

        // The control: the same service, the same absent key, with the authority a Darwin seam
        // carries. Mint authority is what decides this, not anything else about the fixture.
        service.custody.bindMintAuthority(canMintProjectKeys: true)
        #expect(try service.custody.ensureKey(for: foreign).bytes.count == 32)
    }
}
