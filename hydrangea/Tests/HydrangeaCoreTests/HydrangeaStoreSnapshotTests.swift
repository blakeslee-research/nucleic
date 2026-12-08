import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@MainActor
@Suite("Hydrangea store snapshot", .serialized)
struct HydrangeaStoreSnapshotTests {
    private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-store-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func service(at root: URL) -> HydrangeaService {
        HydrangeaService.unsafeUnlatchedForTesting(
            root: root,
            ownerDeviceID: { "self" },
            volumeFreeProvider: { 10_000_000_000 })
    }

    private func head(
        project: UUID, stream: HydrangeaStreamKind, sessionID: String? = nil,
        manifestID: String, sequence: UInt64
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: project, stream: stream, sessionID: sessionID),
            manifestID: manifestID,
            ownerGeneration: 1,
            snapshotSeq: sequence)
    }

    private func configureReplicaSet(
        _ service: HydrangeaService, projects: [UUID], peers: [String]
    ) async {
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .all, capBytes: nil, snapshotSeconds: 60, revision: 1))
        await service.replacePlacementRoster(HydrangeaPlacementRosterSnapshot(
            members: peers.map {
                HydrangeaPlacementPeerAdvertisement(
                    deviceID: $0,
                    canMirrorHydrangea: true,
                    allCopies: false,
                    alwaysOn: false,
                    acceptsNewPlacements: true,
                    advertisedRemainingBytes: 1_000_000_000)
            }))
        let policy = await service.storagePolicy()
        for project in projects {
            await policy.noteVerifiedOwner(projectUUID: project, ownerDeviceID: "self")
        }
    }

    @Test func aggregatesWorstHeadAndCountsOnlyPeersHoldingEveryHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let history = head(
            project: first, stream: .history, sessionID: "s1",
            manifestID: "history-2", sequence: 2)
        let worktree = head(
            project: first, stream: .worktreeSnapshot, sessionID: "s1",
            manifestID: "worktree-2", sequence: 2)
        try await service.store.advanceHead(history)
        try await service.store.advanceHead(worktree)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: first, holdingReason: .owner, updatedAt: Date()))
        await configureReplicaSet(service, projects: [first], peers: ["peer-a", "peer-b"])
        service.activateReplication(transport: .init(
            fetchHeads: { _, _ in [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let coordinator = try #require(service.coordinator)
        await coordinator.replacePeerProjectHeads(
            [history, worktree], peer: "peer-a", projectUUID: first, observedAt: Date())
        await coordinator.replacePeerProjectHeads(
            [
                history,
                head(
                    project: first, stream: .worktreeSnapshot, sessionID: "s1",
                    manifestID: "worktree-1", sequence: 1),
            ],
            peer: "peer-b", projectUUID: first, observedAt: Date())

        let snapshot = await service.storeSnapshot(peers: ["peer-b", "peer-a", "peer-a"])
        let project = try #require(snapshot.projects.first)
        #expect(project.holderCount == 2)
        #expect(project.durability == .reducedRedundancy(reason: "one replica holds it"))
        #expect(project.holdingReason == .owner)
        #expect(snapshot.peers.map(\.deviceID) == ["peer-a", "peer-a", "peer-b"])

        await coordinator.replacePeerProjectHeads(
            [history, worktree], peer: "peer-b", projectUUID: first, observedAt: Date())
        let protected = await service.storeSnapshot(peers: ["peer-a", "peer-b"])
        #expect(protected.projects.first?.holderCount == 3)
        #expect(protected.projects.first?.durability == .protected(holders: 3))
    }

    /// An eviction history we cannot read is not an empty one: the capture gate reads it to learn
    /// which projects were locally evicted, so the snapshot has to say the answer is unavailable
    /// rather than silently reporting "no evictions".
    @Test func unreadableEvictionHistoryIsReportedRatherThanReadAsEmpty() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let clean = await service.storeSnapshot(peers: [])
        #expect(!clean.evictionHistoryUnreadable)

        try Data("not-json".utf8).write(
            to: root.appendingPathComponent("eviction-history.json"))
        let snapshot = await service.storeSnapshot(peers: [])
        #expect(snapshot.evictionHistoryUnreadable)
        #expect(snapshot.lastEvictions.isEmpty)
    }

    // MARK: - Off-main assembly

    // MARK: - Routine decline log throttle

}
