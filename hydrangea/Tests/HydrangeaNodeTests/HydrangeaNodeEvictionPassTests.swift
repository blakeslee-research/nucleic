import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
@testable import HydrangeaNode

@MainActor
@Suite("Hydrangea node eviction pass")
struct HydrangeaNodeEvictionPassTests {
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)
    private static let peerIDs: Set<String> = ["peer-a", "peer-b"]

    private struct Fixture {
        let root: URL
        let service: HydrangeaService
        let projects: [UUID]
        let heads: [UUID: [HydrangeaHead]]
    }

    private func makeFixture(
        projectCount: Int = 1,
        overCap: Bool = true,
        writeLedger: Bool = true,
        knownOwner: Bool = true,
        missingManifest: Bool = false,
        keyless: Bool = false,
        rosterPeers: Set<String> = Self.peerIDs,
        respondingPeers: Set<String> = Self.peerIDs,
        duringConfirmation: (@Sendable (UUID) async -> Void)? = nil
    ) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-pass-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func makeService() -> HydrangeaService {
            HydrangeaService.unsafeUnlatchedForTesting(
                root: root,
                ownerDeviceID: { "self" },
                usageProvider: {
                    overCap ? (total: 100, counted: 100) : (total: 0, counted: 0)
                },
                volumeFreeProvider: { 10_000_000_000 })
        }
        let builder = makeService()
        var headsByProject: [UUID: [HydrangeaHead]] = [:]
        for index in 0..<projectCount {
            let project = UUID()
            let key = try builder.custody.ensureKey(for: project)
            let crypto = HydrangeaCrypto(projectKey: key)
            let manifest = HydrangeaManifest(
                project: .init(uuid: project),
                stream: .history,
                ownerDeviceID: "self",
                ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1),
                payloadKind: .gitPack,
                shards: [],
                createdAtMs: 1)
            let sealed = try manifest.sealed(with: crypto)
            if !missingManifest {
                try await builder.store.putManifest(
                    ciphertext: sealed.ciphertext,
                    expectedID: sealed.id,
                    projectUUID: project)
            }
            let head = manifest.head(manifestID: sealed.id)
            try await builder.store.advanceHead(head)
            headsByProject[project] = [head]
            if writeLedger {
                try await builder.store.writeHoldingLedger(HydrangeaHoldingLedger(
                    projectUUID: project, holdingReason: .owner, updatedAt: Self.now))
            }
        }
        // A mirror holds the ciphertext without ever holding the project key, so the key-less
        // fixture drops both the persisted keys and the custody cache that holds them.
        let service: HydrangeaService
        if keyless {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("keys"))
            service = makeService()
        } else {
            service = builder
        }
        if knownOwner {
            let policy = await service.storagePolicy()
            for project in headsByProject.keys {
                await policy.noteVerifiedOwner(projectUUID: project, ownerDeviceID: "self")
            }
        }
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize,
            capBytes: overCap ? 1 : 9_000_000_000,
            snapshotSeconds: 60,
            revision: 1))
        let roster = HydrangeaPlacementRosterSnapshot(members: rosterPeers.sorted().map {
            HydrangeaPlacementPeerAdvertisement(
                deviceID: $0,
                canMirrorHydrangea: true,
                allCopies: false,
                alwaysOn: false,
                acceptsNewPlacements: true,
                advertisedRemainingBytes: 1_000_000_000)
        })
        await service.replacePlacementRoster(roster)
        let peerHeads = headsByProject
        service.activateReplication(transport: .init(
            fetchHeads: { peer, project in
                if let project { await duringConfirmation?(project) }
                guard respondingPeers.contains(peer), let project else { return nil }
                return peerHeads[project]
            },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        return Fixture(
            root: root,
            service: service,
            projects: headsByProject.keys.sorted { $0.uuidString < $1.uuidString },
            heads: headsByProject)
    }

    private func inventory(
        projects: [UUID],
        complete: Bool = true,
        empty: Bool = false,
        open: Set<UUID> = [],
        recent: Set<UUID> = []
    ) -> HydrangeaStorageInventorySnapshot {
        let owned = empty ? [] : Set(projects)
        return HydrangeaStorageInventorySnapshot(
            capturedAt: Self.now,
            isComplete: complete,
            ownedProjectUUIDs: owned,
            openProjectUUIDs: open,
            sessions: empty ? [] : projects.map {
                .init(
                    sessionID: "session-\($0.uuidString)",
                    projectUUID: $0,
                    isOpen: open.contains($0),
                    lastActiveAt: recent.contains($0)
                        ? Self.now.addingTimeInterval(-1)
                        : Self.now.addingTimeInterval(
                            -HydrangeaEvictionPlanner.recencyWindow - 1))
            })
    }

    private func run(
        _ fixture: Fixture,
        inventory value: HydrangeaStorageInventorySnapshot? = nil,
        connected: Set<String> = Self.peerIDs,
        limit: Int = 32
    ) async -> HydrangeaEvictionPassReport {
        await fixture.service.runEvictionPass(
            inventory: value ?? inventory(projects: fixture.projects),
            connectedPeers: connected,
            now: Self.now,
            inspectLimit: limit)
    }

    /// §Concurrency: preparation runs *before* holder confirmation. Preparation retracts our heads
    /// behind the serving gate, so a second device evaluating the same project at the same moment
    /// cannot count us as one of its confirming holders — which is how two passes used to confirm
    /// each other into deleting the last two copies. The probe reads the store from inside the
    /// confirmation fetch, which is exactly that window.
    @Test("Holder confirmation runs behind the gate a prepared eviction installs")
    func preparationPrecedesConfirmation() async throws {
        let probe = EvictionGateProbe()
        let fixture = try await makeFixture(
            respondingPeers: [],
            duringConfirmation: { [probe] project in await probe.record(project) })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        probe.bind(fixture.service.store)
        let project = fixture.projects[0]

        let report = await run(fixture)
        #expect(report.kept.contains { $0.reason == .confirmationInsufficient })
        #expect(report.evicted == nil)
        // Every peer we asked was asked *after* our own heads went behind the gate.
        #expect(!probe.observations().isEmpty)
        #expect(probe.observations().allSatisfy { $0 })
        // And a keep restores them: the gate is only held for the decision.
        #expect(await fixture.service.store.heads(projectUUID: project).isEmpty == false)
    }

    /// §7.3.1, the escape nobody used to handle. Between prepare and commit the project's heads are
    /// parked behind the serving gate, so *every* exit from that window has to reach a cancel or a
    /// commit. Cancelling the pass mid-confirmation — a quit, a stopped producer — used to unwind
    /// straight out of the loop, leaving the preparation pending: the project served nothing until
    /// the next launch's crash recovery restored it. Unproven is unconfirmed, so the cancellation is
    /// caught, reported, and the heads are put back before the pass returns.
    @Test("A pass cancelled mid-confirmation still restores the project it parked")
    func cancellationDuringConfirmationRestoresTheProject() async throws {
        let pass = PassCancellationBox()
        let fixture = try await makeFixture(
            duringConfirmation: { [pass] _ in await pass.cancelWhenInstalled() })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = fixture.projects[0]

        let task = Task { await run(fixture) }
        await pass.install(task)
        let report = await task.value

        #expect(report.evicted == nil)
        #expect(report.kept.contains { $0.reason == .confirmationInsufficient })
        #expect(report.errors.contains { $0.projectUUID == project })
        // Parked heads are live again…
        #expect(await fixture.service.store.heads(projectUUID: project).isEmpty == false)
        #expect(await fixture.service.store.locallyEvictedProjects() == [])
        // …and nothing was left for a later recovery to resolve, which is the whole point: the
        // pass cleaned up its own window rather than deferring it to the next launch.
        let recovery = try await fixture.service.store.recoverPendingEvictions()
        #expect(recovery.restored.isEmpty)
        #expect(recovery.finalized.isEmpty)
        #expect(recovery.unresolved.isEmpty)
    }

    @Test("Runtime installation recovers a prepared eviction before exposure")
    func installRecoversPendingEviction() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = fixture.projects[0]
        let digest = try await fixture.service.store.headsDigest(project: project)
        guard case .prepared = await fixture.service.store.prepareEviction(
            project: project, expectedHeadsDigest: digest)
        else {
            Issue.record("failed to prepare fixture")
            return
        }

        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("self")
        let replacement = HydrangeaService.unsafeUnlatchedForTesting(
            root: fixture.root, ownerDeviceID: { "self" })
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: .init { _, _, _ in replacement },
            root: fixture.root,
            escrow: .none,
            ownerDeviceID: provider)
        #expect(await replacement.store.heads(projectUUID: project).isEmpty == false)
        let policy = await replacement.storagePolicy()
        #expect(await policy.knownOwners(projectUUID: project) == ["self"])
    }

    @Test("Locally-evicted projects are removed from periodic capture admission")
    func locallyEvictedGateBlocksCapture() async throws {
        let project = UUID()
        let projectInput = HydrangeaService.ProjectInput(
            uuid: project, displayName: "Project", rootPath: "/tmp/project",
            defaultBranch: "main")
        let session = HydrangeaService.SessionInput(
            sessionID: "session", worktreePath: "/tmp/worktree", branch: "branch",
            baseSHA: nil, project: projectInput)
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [session], projects: [projectInput])
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = NodeTestDurabilityRuntime(ownerDeviceID: provider)
        runtime.locallyEvictedProjectSet = [project]
        let harness = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: runtime).factory,
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = harness.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        await clock.releaseOne(duration: .seconds(10))
        await runtime.tickEntered.waitUntilCount()
        #expect(runtime.snapshot().tickSessions == [[]])
        await node.stop()
    }

    /// The strict half of the fallback. "History unreadable, but the project has *some* head" is
    /// not evidence: a completed eviction leaves the directory holding whatever the mesh has since
    /// gossiped at it, and a peer-owned head is exactly what that looks like. Only a head whose
    /// manifest opens with the local key and names this device is proof we are still the producer.
    @Test("Unreadable history admits only a verifiable self-owned head")
    func unreadableHistoryAdmitsOnlyAVerifiableSelfOwnedHead() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-admission-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        let mine = UUID(uuidString: "E0000000-0000-4000-8000-000000000001")!
        let theirs = UUID(uuidString: "E0000000-0000-4000-8000-000000000002")!
        for (project, owner) in [(mine, "self"), (theirs, "peer-B")] {
            let crypto = HydrangeaCrypto(projectKey: try service.custody.ensureKey(for: project))
            let manifest = HydrangeaManifest(
                project: .init(uuid: project), stream: .history, ownerDeviceID: owner,
                ownerGeneration: 1, snapshotSeq: 1, payloadKind: .gitPack, shards: [],
                createdAtMs: 1)
            let sealed = try manifest.sealed(with: crypto)
            try await service.store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
            try await service.store.advanceHead(manifest.head(manifestID: sealed.id))
        }
        // A readable history marks neither project, so ownership never comes into it.
        #expect(await service.captureAdmission(projectUUID: mine) == .admitted)
        #expect(await service.captureAdmission(projectUUID: theirs) == .admitted)

        try Data("{".utf8).write(to: root.appendingPathComponent("eviction-history.json"))
        #expect(await service.captureAdmission(projectUUID: mine) == .admitted)
        #expect(await service.captureAdmission(projectUUID: theirs) == .blockedUnverifiableHead)
        #expect(await service.captureAdmission(projectUUID: UUID()) == .blockedHistoryUnreadable)

        // A key-less mirror can verify nothing at all, so it has no evidence either way.
        try? FileManager.default.removeItem(at: root.appendingPathComponent("keys"))
        let mirror = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        #expect(await mirror.captureAdmission(projectUUID: mine) == .blockedUnverifiableHead)
    }

}

/// Reads the store from inside the confirmation round, where a prepared eviction must already
/// have retracted our heads. Bound after the fixture exists because the transport that calls it
/// is installed by the fixture itself.
private final class EvictionGateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var store: HydrangeaShardStore?
    private var gated: [Bool] = []

    func bind(_ store: HydrangeaShardStore) {
        lock.withLock { self.store = store }
    }

    func record(_ projectUUID: UUID) async {
        guard let store = lock.withLock({ store }) else { return }
        let isGated = await store.heads(projectUUID: projectUUID).isEmpty
        lock.withLock { gated.append(isGated) }
    }

    func observations() -> [Bool] { lock.withLock { gated } }
}

/// Cancels the pass from inside the pass. The task cannot be handed over before it is created, and
/// the confirmation hook may well run first, so a hook that arrives early waits for the handover
/// instead of dropping its cancellation on the floor.
private actor PassCancellationBox {
    private var task: Task<HydrangeaEvictionPassReport, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func install(_ task: Task<HydrangeaEvictionPassReport, Never>) {
        self.task = task
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }

    func cancelWhenInstalled() async {
        if task == nil {
            await withCheckedContinuation { waiters.append($0) }
        }
        task?.cancel()
    }
}

