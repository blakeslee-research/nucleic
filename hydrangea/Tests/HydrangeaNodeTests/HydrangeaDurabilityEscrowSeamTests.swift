import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
@testable import HydrangeaNode

/// The seam half of slice-4 §8.4 leg 1: what `HydrangeaDurabilityEscrowSeam.makeLive` hands a
/// device that has no Keychain. The `#else` branch is the one a runner takes, and the property
/// that matters there is negative — the seam it produces can read a key it was given and cannot
/// write, escrow, or mint one.
@Suite("Hydrangea durability escrow seam", .serialized)
struct HydrangeaDurabilityEscrowSeamTests {
    private let projectA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let foreign = UUID(uuidString: "00000000-0000-0000-0000-0000000000F0")!

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-escrow-seam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A runner's real key source: the portable aggregate the credential mesh landed, read back
    /// through the same `keyBytes` adapter production uses. No mock vault — that type does not
    /// exist in the standalone package, and the point is to test the shipping store.
    private func landedStore(_ home: URL) throws -> HydrangeaRunnerProjectKeyStore {
        let store = HydrangeaRunnerProjectKeyStore(home: home)
        let revisedAt = Date(timeIntervalSinceReferenceDate: 100)
        let bundle = HydrangeaProjectKeyBundle(
            producerDeviceID: "MAC-PRODUCER",
            producerRevision: 1,
            revisedAt: revisedAt,
            projects: [
                .init(
                    projectUUID: projectA,
                    generations: [
                        .init(generation: 1, keyBytes: Data(repeating: 0xA1, count: 32)),
                        .init(generation: 2, keyBytes: Data(repeating: 0xA2, count: 32)),
                    ],
                    activeGeneration: 2,
                    revisedAt: revisedAt),
            ])
        _ = try store.merge(
            bundle, outerUpdatedAt: revisedAt, authenticatedProducerDeviceID: "MAC-PRODUCER")
        // Reconstruct: the seam a booting daemon binds reads a store it did not just write.
        return HydrangeaRunnerProjectKeyStore(home: home)
    }

    private func adapter(
        _ store: HydrangeaRunnerProjectKeyStore
    ) -> @Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey? {
        { uuid, generation in
            store.keyBytes(projectUUID: uuid, generation: generation)
                .flatMap { try? HydrangeaCrypto.ProjectKey(bytes: $0) }
        }
    }

    @Test("Bound into custody, the runner seam answers per exact generation and mints nothing")
    func runnerSeamPopulatesCustody() throws {
        let store = try landedStore(try temporaryDirectory())
        let seam = HydrangeaDurabilityEscrowSeam.runner(recoverGeneration: adapter(store))
        let root = try temporaryDirectory()

        // Exactly how `HydrangeaDurabilityRuntimeFactory.live` binds it.
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, escrow: seam.escrow, recover: seam.recover)
        custody.bindGenerationAware(
            escrow: seam.escrowGeneration, recover: seam.recoverGeneration)

        #expect(custody.key(for: projectA, generation: 1)?.bytes
            == Data(repeating: 0xA1, count: 32))
        #expect(custody.key(for: projectA, generation: 2)?.bytes
            == Data(repeating: 0xA2, count: 32))
        #expect(custody.key(for: projectA, generation: 3) == nil)
        #expect(custody.key(for: foreign, generation: 1) == nil)

        // A slot custody could not recover leaves no trace: no key file, so a later read cannot
        // pick up a key this device was never given.
        let keyFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("keys").path)) ?? []
        #expect(!keyFiles.contains { $0.hasPrefix(foreign.uuidString) })
        #expect(keyFiles.sorted() == [
            "\(projectA.uuidString).g2.key", "\(projectA.uuidString).key",
        ])
    }

    #if canImport(Security)
    #else
    #endif

    @MainActor
    @Test("A standalone runner that reads a vault still cannot release custody itself")
    func standaloneVaultRunnerFailsClosed() async throws {
        let store = try landedStore(try temporaryDirectory())
        let seam = HydrangeaDurabilityEscrowSeam.runner(
            recoverGeneration: adapter(store),
            releaseStartupLatch: { service in
                try service.releaseStandaloneProjectKeyCustodyAfterReconstruction()
            })
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("standalone-runner")
        do {
            _ = try HydrangeaDurabilityRuntimeFactory.live.makeRuntime(root, seam, owner)
            Issue.record("a vault-reading runner released custody without its vault's revocations")
        } catch HydrangeaProjectKeyStoreError.inventoryReconciliationRequired {
            // Expected: the vault's revocations live where Core cannot prove them.
        }
    }

}
