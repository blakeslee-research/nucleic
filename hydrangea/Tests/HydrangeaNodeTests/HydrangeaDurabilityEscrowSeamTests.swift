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

    @Test("A runner seam reads the aggregate and can escrow nothing")
    func runnerSeamRecoversWithoutEscrowing() throws {
        let store = try landedStore(try temporaryDirectory())
        let seam = HydrangeaDurabilityEscrowSeam.runner(recoverGeneration: adapter(store))

        #expect(seam.escrow == nil)
        #expect(seam.escrowGeneration == nil)
        #expect(seam.prepareProjectKeyServiceMigration == nil)
        // The inventory gate: a device that cannot escrow never becomes a bundle producer, so a
        // key handed to this runner can never come back out as one it claims to own.
        #expect(!seam.producesProjectKeys)
        #expect(seam.startLatched)

        let recoverGeneration = try #require(seam.recoverGeneration)
        #expect(try recoverGeneration(projectA, 2)?.bytes == Data(repeating: 0xA2, count: 32))
        // The unqualified legacy caller lands on generation 1 explicitly, not on whatever the
        // active generation happens to be.
        let recover = try #require(seam.recover)
        #expect(try recover(projectA)?.bytes == Data(repeating: 0xA1, count: 32))
        #expect(try recoverGeneration(projectA, 3) == nil)
        #expect(try recoverGeneration(foreign, 1) == nil)
    }

    @Test("A runner with no key source at all gets the empty seam")
    func runnerWithoutSourceIsNoneSeam() {
        let seam = HydrangeaDurabilityEscrowSeam.runner(recoverGeneration: nil)
        #expect(seam.escrow == nil)
        #expect(seam.escrowGeneration == nil)
        #expect(seam.recover == nil)
        #expect(seam.recoverGeneration == nil)
        #expect(!seam.producesProjectKeys)
        #expect(seam.startLatched)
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
    @Test("A device with a Keychain keeps escrowing and ignores the runner source")
    func darwinMakeLiveStaysAProducer() throws {
        let store = try landedStore(try temporaryDirectory())
        let seam = HydrangeaDurabilityEscrowSeam.makeLive(
            projectKeyServiceActivated: false, runnerRecoverGeneration: adapter(store))
        #expect(seam.escrow != nil)
        #expect(seam.escrowGeneration != nil)
        #expect(seam.producesProjectKeys)
    }
    #else
    @Test("Without a Keychain, makeLive is exactly the runner seam over the given source")
    func linuxMakeLiveIsTheRunnerSeam() throws {
        let store = try landedStore(try temporaryDirectory())
        let seam = HydrangeaDurabilityEscrowSeam.makeLive(
            projectKeyServiceActivated: false, runnerRecoverGeneration: adapter(store))
        #expect(seam.escrow == nil)
        #expect(seam.escrowGeneration == nil)
        #expect(!seam.producesProjectKeys)
        let recoverGeneration = try #require(seam.recoverGeneration)
        #expect(try recoverGeneration(projectA, 2)?.bytes == Data(repeating: 0xA2, count: 32))
        #expect(try recoverGeneration(foreign, 1) == nil)

        // The shipping default: no runner source configured yet, so the seam is inert rather
        // than a device that silently starts minting its own keys.
        #expect(!HydrangeaDurabilityEscrowSeam.makeLive(
            projectKeyServiceActivated: false).producesProjectKeys)
        #expect(HydrangeaDurabilityEscrowSeam.makeLive(
            projectKeyServiceActivated: false).recoverGeneration == nil)
    }
    #endif

    @MainActor
    @Test("Standalone live custody starts latched and has a verified release authority")
    func standaloneLiveOwnsReconstructionAndRelease() async throws {
        let seam = HydrangeaDurabilityEscrowSeam.live
        #expect(seam.startLatched)
        #expect(seam.releaseStartupLatch != nil)
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("standalone-device")

        let runtime = try HydrangeaDurabilityRuntimeFactory.live.makeRuntime(
            root, seam, owner)
        let service = try #require(await runtime.hydrangeaService)
        #expect(!service.custody.startupLatched)
        #expect(service.custody.quarantineState == .none)
        #if !canImport(Security)
        // Without Keychain escrow the standalone route is a self-contained receiver (2026-10-16,
        // D1): no producer inventory, no vault, so custody's own markers are the whole
        // reconstruction. This used to throw inventoryReconciliationRequired (error 14), which
        // kept every standalone Linux node's durability off.
        #expect(!service.custody.canMintProjectKeys)
        #expect(!service.custody.hasExternalKeySource)
        #endif
    }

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

    @MainActor
    @Test("A producer without an inventory still cannot release custody")
    func producerWithoutInventoryFailsClosed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = HydrangeaService(
            root: root, escrow: { _, _ in }, ownerDeviceID: { "producer" }, startLatched: true)
        #expect(service.custody.canMintProjectKeys)
        do {
            try service.releaseStandaloneProjectKeyCustodyAfterReconstruction()
            Issue.record("a producer released custody with no inventory to reconcile")
        } catch HydrangeaProjectKeyStoreError.inventoryReconciliationRequired {}
        #expect(service.custody.startupLatched)
    }

    @MainActor
    @Test("A self-contained receiver never mints and serves only keys delivered to it")
    func selfContainedReceiverHoldsOnlyDeliveredKeys() async throws {
        let seam = HydrangeaDurabilityEscrowSeam.runner(
            recoverGeneration: nil,
            releaseStartupLatch: { service in
                try service.releaseStandaloneProjectKeyCustodyAfterReconstruction()
            })
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("standalone-receiver")
        let runtime = try HydrangeaDurabilityRuntimeFactory.live.makeRuntime(root, seam, owner)
        let custody = try #require(await runtime.hydrangeaService).custody
        #expect(!custody.startupLatched)

        do {
            _ = try custody.ensureKey(for: projectA)
            Issue.record("a self-contained receiver minted a project key")
        } catch HydrangeaKeyCustodyError.mintNotPermitted {}
        #expect(custody.key(for: projectA, generation: 1) == nil)

        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xD1, count: 32))
        try custody.installDeliveredKey(delivered, projectUUID: projectA, generation: 1)
        #expect(custody.key(for: projectA, generation: 1)?.bytes == delivered.bytes)
        #expect(try custody.isDeliveredKey(projectUUID: projectA, generation: 1))
        #expect(custody.key(for: foreign, generation: 1) == nil)
        let keyFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("keys").path)) ?? []
        #expect(keyFiles.filter { $0.hasSuffix(".key") } == ["\(projectA.uuidString).key"])
    }
}
