import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
@testable import HydrangeaNode

@Suite("Hydrangea durability policy")
struct HydrangeaDurabilityPolicyTests {
    private func settings(
        mode: HydrangeaStorageMode = .optimize,
        diskCapGiB: Int = 2,
        snapshotSeconds: Int = 20,
        revision: UInt64 = 1
    ) throws -> HydrangeaSettingsSnapshot {
        try HydrangeaSettingsSnapshot(
            storageMode: mode,
            diskCapGiB: diskCapGiB,
            snapshotSeconds: snapshotSeconds,
            relayAllowed: true,
            paranoidMode: false,
            revision: revision)
    }

    private func install(
        _ runtime: NodeTestDurabilityRuntime,
        in box: HydrangeaDurabilityRuntimeBox,
        provider: HydrangeaOwnerDeviceIDProvider
    ) async throws {
        try await box.installIfNeeded(
            factory: HydrangeaDurabilityRuntimeFactory { _, _, _ in runtime },
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-policy-\(UUID().uuidString)"),
            escrow: .none,
            ownerDeviceID: provider)
    }

    @Test("Settings project to bytes, role, and optional cap")
    func policyProjectsSettings() throws {
        let optimize = HydrangeaDurabilityPolicy(try settings(diskCapGiB: 3, revision: 7))
        #expect(optimize.storageMode == .optimize)
        #expect(optimize.diskCapBytes == 3 * 1_073_741_824)
        #expect(optimize.snapshotSeconds == 20)
        #expect(optimize.revision == 7)
        #expect(optimize.role == .optimize)
        expectEqual(optimize.capBytes, 3 * 1_073_741_824)

        let all = HydrangeaDurabilityPolicy(try settings(mode: .all, diskCapGiB: 64))
        #expect(all.role == .all)
        #expect(all.diskCapBytes == 64 * 1_073_741_824)
        expectEqual(all.capBytes, nil)
    }

    @Test("Runtime box ignores policy revisions older than its cache")
    func boxPolicyRevisionIsMonotonic() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let box = HydrangeaDurabilityRuntimeBox()
        try await install(runtime, in: box, provider: provider)
        let revisionTwo = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 30, revision: 2))
        let revisionOne = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 10, revision: 1))
        let revisionThree = HydrangeaDurabilityPolicy(try settings(snapshotSeconds: 45, revision: 3))

        await box.updatePolicy(revisionTwo)
        await box.updatePolicy(revisionOne)
        await box.updatePolicy(revisionThree)

        #expect(await runtime.recordedPolicyUpdates() == [revisionTwo, revisionThree])
    }

    @Test("Policy and roster cached before install are applied before exposure")
    func cachedConfigurationIsAppliedOnInstall() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let box = HydrangeaDurabilityRuntimeBox()
        let policy = HydrangeaDurabilityPolicy(try settings(revision: 4))
        let roster = HydrangeaPlacementRosterSnapshot(members: [
            HydrangeaPlacementPeerAdvertisement(
                deviceID: "peer-a", canMirrorHydrangea: true, allCopies: false, alwaysOn: false,
                acceptsNewPlacements: true, advertisedRemainingBytes: 1_073_741_824)
        ])

        await box.updatePolicy(policy)
        await box.replacePlacementRoster(roster)
        #expect(await box.withRuntime { _ in true } == nil)

        try await install(runtime, in: box, provider: provider)

        #expect(await runtime.recordedPolicyUpdates() == [policy])
        #expect(await runtime.recordedPlacementRosters() == [roster])
        #expect(await box.withRuntime { _ in true } == true)
    }

    @Test("A policy update lands while production is stopping and draining")
    func liveUpdateBypassesProducingAdmission() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("owner-device")
        let tickGate = NodeTestSuspensionGate()
        let runtime = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, tickGate: tickGate)
        }
        let box = HydrangeaDurabilityRuntimeBox()
        try await install(runtime, in: box, provider: provider)
        await box.startProducing()
        let tick = Task {
            await box.withProducingRuntime { runtime in
                await runtime.tick(sessions: [], projects: [], now: .distantPast)
            }
        }
        await runtime.tickEntered.waitUntilCount()
        await box.beginStoppingProduction()
        let policy = HydrangeaDurabilityPolicy(try settings(revision: 5))

        await box.updatePolicy(policy)

        #expect(await runtime.recordedPolicyUpdates() == [policy])
        await tickGate.release()
        _ = await tick.value
        await box.drainProducingOperations()
    }

    @MainActor
    @Test("Typed policy updates retain settings-driven cadence reconfiguration")
    func typedPolicyUpdatesCadence() async throws {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-policy-service-\(UUID().uuidString)"),
            ownerDeviceID: { "self" })

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(snapshotSeconds: 45, revision: 6)))

        #expect(service.snapshotInterval == 45)
    }

    @MainActor
    @Test("Advertisement is absent before policy and populated afterward")
    func advertisementRequiresPolicy() async throws {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-advertisement-\(UUID().uuidString)"),
            ownerDeviceID: { "self" },
            selfAlwaysOn: true,
            usageProvider: { (total: 512, counted: 256) },
            volumeFreeProvider: { 3 * 1_073_741_824 })
        #expect(await service.currentStorageAdvertisement() == nil)

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(diskCapGiB: 2, revision: 8)))

        let advertisement = try #require(await service.currentStorageAdvertisement())
        #expect(advertisement.role == .optimize)
        expectEqual(advertisement.advertisedRemainingBytes, 1_879_048_192)
        #expect(advertisement.acceptsNewPlacements)
        #expect(advertisement.alwaysOn)
    }

    @MainActor
    @Test("Unknown usage fails closed in optimize mode")
    func unknownUsageFailsClosed() async throws {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-unknown-usage-\(UUID().uuidString)"),
            ownerDeviceID: { "self" },
            usageProvider: { nil },
            volumeFreeProvider: { 100 * 1_073_741_824 })

        await service.updatePolicy(HydrangeaDurabilityPolicy(
            try settings(mode: .optimize, diskCapGiB: 2, revision: 9)))

        let advertisement = try #require(await service.currentStorageAdvertisement())
        expectEqual(advertisement.advertisedRemainingBytes, 0)
        #expect(!advertisement.acceptsNewPlacements)
    }

    /// §Capacity, production shape: no `usageProvider` at all. The service measures the store it
    /// already owns, and applies the counted-against-cap allow-list to what it measures.
    ///
    /// Provider-only accounting is what made this necessary. The live factory passed no provider,
    /// so usage read as nil on every Optimized Mac — and `evaluate` folds a nil into an effective
    /// remainder of zero, which advertises no budget, declines every placement, and can never see
    /// cap pressure. The two advertisements below differ by exactly one 256 MiB bucket, which is
    /// only possible if the mirrored bytes were both *measured* and *counted*.
    @MainActor
    @Test("A service with no usage provider measures its own store")
    func serviceWithoutUsageProviderMeasuresItsOwnStore() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-measured-usage-\(UUID().uuidString)")
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root,
            ownerDeviceID: { "self" },
            volumeFreeProvider: { 100 * 1_073_741_824 })
        let mirrored = UUID(uuidString: "D1B5F3A0-0000-4000-8000-000000000001")!
        let blob = Data(repeating: 7, count: 4_096)
        try await service.store.putShard(
            ciphertext: blob, expectedID: HydrangeaCrypto.blobID(blob), projectUUID: mirrored)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: mirrored, holdingReason: .replica, updatedAt: Date()))

        let cap: UInt64 = 2 * 1_073_741_824
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 20, revision: 1))

        let mirroring = try #require(await service.currentStorageAdvertisement())
        #expect(mirroring.acceptsNewPlacements)
        // 2 GiB minus the mirrored bytes, floored to the bucket: seven buckets, not eight.
        expectEqual(mirroring.advertisedRemainingBytes, 7 * HydrangeaStorageBudget.bucketBytes)

        // The same bytes, now held as owner: measured all the same, but outside the cap's
        // allow-list, so the eighth bucket comes back.
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: mirrored, holdingReason: .owner, updatedAt: Date()))
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 20, revision: 2))

        let owning = try #require(await service.currentStorageAdvertisement())
        #expect(owning.acceptsNewPlacements)
        expectEqual(owning.advertisedRemainingBytes, 8 * HydrangeaStorageBudget.bucketBytes)
    }

    /// §7.3.1 reporting. A prepared eviction crash recovery could neither restore nor finalize
    /// still has its serving gate on, so the install-time outcome is kept rather than discarded —
    /// the box holds it for the diagnostics snapshot the producer publishes.
    @Test("Install-time eviction recovery counts are kept for diagnostics")
    func installKeepsEvictionRecoveryCounts() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        await MainActor.run { runtime.evictionRecoveryCountsValue = (recovered: 2, unresolved: 1) }
        let box = HydrangeaDurabilityRuntimeBox()

        try await install(runtime, in: box, provider: provider)

        let counts = await box.evictionRecoveryCounts()
        #expect(counts.recovered == 2)
        #expect(counts.unresolved == 1)
    }

    /// Regression for the 0.8.1 (996) launch crash: `reconcileServerIfNeeded` installs the
    /// durability runtime — which recovers evictions and warms the verified-owner index — before
    /// it has loaded the identity and installed the owner-device provider. On any Mac whose store
    /// already held a project with a verifiable head, that warm-up touched the storage policy,
    /// whose owner-device seam trapped on the unresolved provider.
    @MainActor
    @Test("Live runtime installs and warms before the owner identity resolves")
    func liveRuntimeInstallsBeforeIdentityResolves() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-unresolved-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Seed one project with a verifiable head, the shape every upgraded Mac launches with.
        let project = UUID()
        let builder = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        let crypto = HydrangeaCrypto(projectKey: try builder.custody.ensureKey(for: project))
        let manifest = HydrangeaManifest(
            project: .init(uuid: project),
            stream: .history,
            ownerDeviceID: "self",
            ownerGeneration: 1,
            snapshotSeq: 1,
            payloadKind: .gitPack,
            shards: [],
            createdAtMs: 1)
        let sealed = try manifest.sealed(with: crypto)
        try await builder.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        try await builder.store.advanceHead(manifest.head(manifestID: sealed.id))

        // The production path: the live factory against a provider nothing has installed yet.
        let provider = HydrangeaOwnerDeviceIDProvider()
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: .live, root: root, escrow: .none, ownerDeviceID: provider)
        let installed = try #require(await box.withRuntime { runtime in
            await runtime.recoverPendingEvictions()
        })
        #expect(installed.isEmpty)

        // The same runtime, asked directly: unresolved identity fails closed, and resolving the
        // provider later flips the answer without rebuilding anything.
        let runtime = try await HydrangeaDurabilityRuntimeFactory.live.makeRuntime(
            root, .none, provider)
        let service = try #require(runtime as? HydrangeaService)
        _ = await service.recoverPendingEvictions()
        await service.replacePlacementRoster(.init(members: []))
        #expect(await service.storagePolicy().holdDecision(projectUUID: project) == .unknown)

        provider.install("self")
        await service.replacePlacementRoster(.init(members: []))
        #expect(await service.storagePolicy().holdDecision(projectUUID: project) == .owner)
    }

    /// `reconcileServerIfNeeded` resolves the identity and installs the owner-device provider
    /// *before* it installs the durability runtime, so the runtime's install-time warm-up can
    /// never run against an unresolved provider (the 0.8.1 (996) launch crash).
    @Test("The owner identity is installed before the durability runtime is made")
    func identityResolvesBeforeDurabilityInstalls() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let recorder = ResolvedAtMakeRecorder()
        let durability = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, provider in
                recorder.record(provider.isResolved())
                return durability
            },
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()
        #expect(recorder.values == [true])
        await node.stop()
    }

    /// The node's single project mutation fence reaches the service the durability box installs.
    ///
    /// It cannot be observed through `HydrangeaDurabilityRuntime`, which deliberately does not
    /// model project arbitration, so the box asks the runtime for its concrete service and assigns
    /// the factory's fence before anything can produce with it. Without that wire a dispatch
    /// capture has no waiting reader lease to take and refuses with `.ineligible(.fenceUnavailable)`
    /// — materialization would be dead on a real node while every unit test still passed.
    @Test("A node-constructed durability runtime's service carries the node's project fence")
    func nodeInstalledServiceCarriesTheProjectMutationFence() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        // The live factory: exactly what ships, and the only conformer that answers
        // `hydrangeaService` with anything.
        let runtime = NodeTestRuntime(ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()

        let box = await node.durabilityRuntimeBox
        let service = try #require(
            await box.withRuntime { installed in await installed.hydrangeaService } ?? nil)
        let installedFence = await MainActor.run { service.projectMutationFence }
        #expect(await installedFence === node.projectMutationFence)
        await node.stop()
    }
}

/// Records whether the owner-device provider was resolved at the moment the factory was invoked.
private final class ResolvedAtMakeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record(_ resolved: Bool) { lock.withLock { recorded.append(resolved) } }
}
