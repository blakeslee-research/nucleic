import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §15 phase 3 (service half): enrollment as an honest inability, the
/// produce-on-tick pipeline (worktree + session history + project-base history), cadence
/// gating, head announcements, and key custody with injectable escrow.
@Suite("Hydrangea service", .serialized, .localGitTransport)
struct HydrangeaServiceTests {
    private let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!

    private struct Fixture {
        let git = GitRunner()
        let root: URL
        var repo: String { root.appendingPathComponent("repo").path }
        var sessionWT: String { root.appendingPathComponent("wt").path }
        var hydrangeaRoot: URL { root.appendingPathComponent("hydrangea-root") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func write(_ name: String, _ contents: String, in dir: String) throws {
            try Data(contents.utf8).write(
                to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-service-\(UUID().uuidString)", isDirectory: true)
        let f = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repo), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repo)
        try await f.sh(["config", "user.name", "Fixture"], in: f.repo)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: f.repo)
        // A throwaway fixture repo must not inherit the developer's commit signing: an agent-backed
        // signer (1Password, gpg-agent, a hardware key) fails or prompts in a test process, which
        // fails the whole suite at `commit` for reasons that have nothing to do with what is under
        // test.
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repo)
        try await f.sh(["config", "tag.gpgsign", "false"], in: f.repo)
        try f.write("README.md", "hydrangea service fixture\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "init"], in: f.repo)
        return f
    }

    @MainActor
    private func makeService(_ f: Fixture) -> HydrangeaService {
        HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { "host-A" })
    }

    @MainActor
    private func makeSession(_ f: Fixture) async throws -> HydrangeaService.SessionInput {
        try await f.sh(["worktree", "add", f.sessionWT, "-b", "nucleic/svc-session", "main"], in: f.repo)
        try f.write("work.txt", "uncommitted work\n", in: f.sessionWT)
        return HydrangeaService.SessionInput(
            sessionID: "svc-1", worktreePath: f.sessionWT, branch: "nucleic/svc-session",
            baseSHA: try await f.sh(["rev-parse", "main"], in: f.repo),
            project: HydrangeaService.ProjectInput(
                uuid: projectUUID, displayName: "Test Project",
                rootPath: f.repo, defaultBranch: "main"))
    }

    @MainActor
    private func putProjectHistoryHead(
        on service: HydrangeaService, owner: String, generation: UInt64, seq: UInt64
    ) async throws -> HydrangeaHead {
        let key = try service.custody.ensureKey(for: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: nil,
            ownerDeviceID: owner, ownerGeneration: generation, snapshotSeq: seq,
            payloadKind: .gitPack, shards: [], createdAtMs: seq)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealed.id)
        try await service.store.advanceHead(head)
        return head
    }

    // MARK: - Produce pipeline

    @MainActor
    @Test func tickProducesAllStreamsAndAnnouncesHeads() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }
        await service.tick(sessions: [session])

        let heads = await service.store.heads(projectUUID: projectUUID)
        // The worktree snapshot, the session-branch history chain, and the per-project base
        // chain (the future release fence's carrier) all advanced.
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")] != nil)
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: "svc-1")] != nil)
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)] != nil)
        #expect(Set(announced) == Set(heads.keys))

        // The serve-all snapshot covers this project (the bridge's nil-project answer).
        #expect(await service.headsSnapshot(projectUUID: nil).count == heads.count)
    }

    @MainActor
    @Test func cadenceGatesRepeatTicksButTurnBoundaryForces() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        await service.tick(sessions: [session])
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]

        // A new edit, but the cadence window hasn't elapsed ⇒ the plain tick skips it.
        try f.write("work.txt", "edited again\n", in: f.sessionWT)
        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: projectUUID)[key] == first)

        // A turn boundary always snapshots (D8) — tickSession forces the capture.
        await service.tickSession(session)
        let second = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(second != first)
        #expect(second?.snapshotSeq == (first?.snapshotSeq ?? 0) + 1)
    }

    @MainActor
    @Test func nodeSettingsReconfigureTheLiveSnapshotCadence() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]

        service.updateSnapshotInterval(45)
        #expect(service.snapshotInterval == 45)
        try f.write("work.txt", "settings-driven cadence\n", in: f.sessionWT)
        await service.tick(sessions: [session], now: startedAt.addingTimeInterval(30))
        #expect(await service.store.heads(projectUUID: projectUUID)[key] == first)

        await service.tick(sessions: [session], now: startedAt.addingTimeInterval(46))
        #expect(await service.store.heads(projectUUID: projectUUID)[key] != first)
    }

    @MainActor
    @Test func localOnlyProjectDetectedAndProducesWholeGraphChain() async throws {
        let f = try await makeFixture()  // no origin remote ⇒ localOnly (D9)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])

        let baseKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)
        let head = try #require(await service.store.heads(projectUUID: projectUUID)[baseKey])
        let manifest = try #require(
            try await service.store.manifest(id: head.manifestID, projectUUID: projectUUID))
        #expect(manifest.project.localOnly == true)
        // No origin negative ⇒ the pack carries the whole reachable graph (non-empty).
        #expect(!manifest.shards.isEmpty)
    }

    @MainActor
    @Test func projectWriterResumesOwnEpochBesideAForeignHighGeneration() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        let firstService = makeService(f)
        let first = try #require(await firstService.produceBaseHistoryNow(project))
        #expect(first.ownerDeviceID == "host-A")
        #expect(first.ownerGeneration == 1)
        #expect(try await firstService.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 1)
        let foreign = try await putProjectHistoryHead(
            on: firstService, owner: "host-B", generation: 99, seq: 7)

        try f.write("second.txt", "own lane resumes\n", in: f.repo)
        try await f.sh(["add", "second.txt"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "own lane resumes"], in: f.repo)
        let restarted = makeService(f)
        let second = try #require(await restarted.produceBaseHistoryNow(project))
        let secondManifest = try #require(
            try await restarted.store.manifest(
                id: second.manifestID, projectUUID: projectUUID))
        #expect(second.ownerDeviceID == "host-A")
        #expect(second.ownerGeneration == 1)
        #expect(second.snapshotSeq == 2)
        #expect(secondManifest.parentManifest == first.manifestID)
        #expect(try await restarted.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 1)

        let snapshot = await restarted.headsSnapshot(projectUUID: projectUUID)
        #expect(snapshot.map(\.key).filter { $0 == first.key }.count == 2)
        #expect(snapshot.contains { $0.manifestID == foreign.manifestID })
        #expect(snapshot.filter { $0.key.stream == .history }.map(\.ownerDeviceID)
            == ["host-A", "host-B"])
        #expect(snapshot.filter { $0.key.stream == .worktreeSnapshot }.map(\.ownerDeviceID)
            == ["host-A"])
    }

    @MainActor
    @Test func aLostWriterEpochPublishesTwoParentlessHeadsBeforeEitherAnnouncement() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        let firstService = makeService(f)
        _ = try #require(await firstService.produceBaseHistoryNow(project))
        try FileManager.default.removeItem(
            at: f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json"))

        let restarted = makeService(f)
        // The pair must be *staged* before either head is announced: an observer woken by the
        // first callback must never be able to see a half-published epoch. Counting the
        // announcements alone cannot tell the atomic pair write apart from two sequential
        // `advanceHead` calls, which would stage one head, announce it, and only then write the
        // second — so each callback samples what `heads.json` already holds on disk.
        let headsFile = f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        func stagedStreams() -> Set<HydrangeaStreamKind> {
            guard let data = try? Data(contentsOf: headsFile),
                  let staged = try? JSONDecoder().decode([HydrangeaHead].self, from: data)
            else { return [] }
            return Set(staged.map(\.key.stream))
        }
        var announced: [HydrangeaHead] = []
        var stagedAtAnnouncement: [Set<HydrangeaStreamKind>] = []
        restarted.onHeadAdvanced = {
            announced.append($0)
            stagedAtAnnouncement.append(stagedStreams())
        }
        let recovered = try #require(await restarted.produceBaseHistoryNow(project))
        let manifest = try #require(try await restarted.store.manifest(
            id: recovered.manifestID, projectUUID: projectUUID))
        #expect(recovered.ownerDeviceID == "host-A")
        #expect(recovered.ownerGeneration == 2)
        #expect(recovered.snapshotSeq == 1)
        #expect(manifest.parentManifest == nil)
        let heads = await restarted.store.heads(projectUUID: projectUUID)
        let root = try #require(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: nil)])
        let rootManifest = try #require(try await restarted.store.manifest(
            id: root.manifestID, projectUUID: projectUUID))
        #expect(root.ownerGeneration == 2)
        #expect(root.snapshotSeq == 1)
        #expect(rootManifest.parentManifest == nil)
        #expect(Set(announced.map(\.key.stream)) == [.history, .worktreeSnapshot])
        #expect(announced.count == 2)
        #expect(stagedAtAnnouncement.count == 2)
        #expect(stagedAtAnnouncement.allSatisfy { $0 == [.history, .worktreeSnapshot] })
        #expect(try await restarted.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 2)
        #expect(try await restarted.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-B") == nil)
    }

    @MainActor
    @Test func transientPeerFetchFailureNeverIncrementsTheOwnEpoch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        let firstService = makeService(f)
        let oldHead = try #require(await firstService.produceBaseHistoryNow(project))
        try FileManager.default.removeItem(
            at: f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json"))

        let restarted = makeService(f)
        restarted.activateReplication(transport: .init(
            fetchHeads: { _, _ in nil },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let coordinator = try #require(restarted.coordinator)
        await coordinator.replacePeerProjectHeads(
            [oldHead], peer: "temporary-peer", projectUUID: projectUUID, observedAt: Date())

        #expect(await restarted.produceBaseHistoryNow(project) == nil)
        #expect(try await restarted.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 1)
        #expect(await restarted.store.writerHeads(projectUUID: projectUUID).isEmpty)
    }

    @MainActor
    @Test func restartAfterUnpublishedIncrementSkipsToAHigherParentlessEpoch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        let firstService = makeService(f)
        _ = try #require(await firstService.produceBaseHistoryNow(project))
        try FileManager.default.removeItem(
            at: f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
                .appendingPathComponent("heads.json"))

        let interrupted = makeService(f)
        #expect(await interrupted.produceBaseHistoryNow(
            project, branch: "missing-before-publication") == nil)
        #expect(try await interrupted.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 2)

        let restarted = makeService(f)
        let published = try #require(await restarted.produceBaseHistoryNow(project))
        let manifest = try #require(try await restarted.store.manifest(
            id: published.manifestID, projectUUID: projectUUID))
        #expect(published.ownerGeneration == 3)
        #expect(published.snapshotSeq == 1)
        #expect(manifest.parentManifest == nil)
    }

    @MainActor
    @Test func everyWriterLaneMustBeExactlyConfirmedBeforeWholeProjectEviction() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot,
            ownerDeviceID: { "self" },
            usageProvider: { (total: 100, counted: 100) },
            volumeFreeProvider: { 10_000_000_000 })
        let laneA = try await putProjectHistoryHead(
            on: service, owner: "owner-a", generation: 1, seq: 1)
        let laneB = try await putProjectHistoryHead(
            on: service, owner: "owner-b", generation: 1, seq: 1)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .unassigned,
            unassignedSince: now.addingTimeInterval(-HydrangeaEvictionPlanner.graceInterval - 1),
            updatedAt: now))

        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1, snapshotSeconds: 60, revision: 1))
        let connected: Set<String> = ["owner-a", "owner-b", "peer-a", "peer-b"]
        await service.replacePlacementRoster(.init(members: connected.sorted().map {
            HydrangeaPlacementPeerAdvertisement(
                deviceID: $0, canMirrorHydrangea: true, allCopies: false,
                alwaysOn: false, acceptsNewPlacements: true,
                advertisedRemainingBytes: 1_000_000_000)
        }))
        let policy = await service.storagePolicy()
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-a")
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-b")
        let inventory = HydrangeaStorageInventorySnapshot(
            capturedAt: now, isComplete: true, ownedProjectUUIDs: [UUID()],
            openProjectUUIDs: [], sessions: [])

        // Every candidate can prove lane A, but nobody reports lane B. Unioning peer ids would
        // incorrectly authorize deletion here; the lane-local confirmation map must keep it.
        service.activateReplication(transport: .init(
            fetchHeads: { _, project in project == self.projectUUID ? [laneA] : [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let kept = await service.runEvictionPass(
            inventory: inventory, connectedPeers: connected, now: now,
            confirmationDeadline: 1)
        #expect(kept.evicted == nil)
        #expect(kept.kept.contains { $0.reason == .confirmationInsufficient })
        #expect(try await service.store.strictWriterHeads(projectUUID: projectUUID).count == 2)

        // Once the same exact peers prove both stored lanes, the writer-head digest survives the
        // prepare/commit transaction and the whole project can be reclaimed.
        service.activateReplication(transport: .init(
            fetchHeads: { _, project in project == self.projectUUID ? [laneA, laneB] : [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let evicted = await service.runEvictionPass(
            inventory: inventory, connectedPeers: connected, now: now,
            confirmationDeadline: 1)
        #expect(evicted.evicted?.projectUUID == projectUUID)
    }

    // MARK: - Key-less mirror eviction (§4.3: presence is a key-less question)

    /// Store one head whose manifest was sealed with a key the service never holds, so
    /// `custody.key(for:)` stays nil: a genuine key-less mirror holding ciphertext it cannot read.
    /// `headOwner` is written straight onto the head so a legacy nil-writer head can be produced,
    /// which `HydrangeaManifest.head(manifestID:)` cannot express.
    @MainActor
    @discardableResult
    private func putUnreadableHead(
        on service: HydrangeaService,
        sealedWith key: HydrangeaCrypto.ProjectKey,
        stream: HydrangeaStreamKind,
        sessionID: String?,
        manifestOwner: String,
        headOwner: String?,
        generation: UInt64 = 1,
        seq: UInt64 = 1
    ) async throws -> HydrangeaHead {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream, sessionID: sessionID,
            ownerDeviceID: manifestOwner, ownerGeneration: generation, snapshotSeq: seq,
            payloadKind: .gitPack, shards: [], createdAtMs: seq)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let head = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: sessionID),
            manifestID: sealed.id, ownerGeneration: generation, snapshotSeq: seq,
            ownerDeviceID: headOwner)
        try await service.store.advanceHead(head)
        return head
    }

    /// A key-less mirror under cap pressure with a roster, an elapsed unassigned grace, and both
    /// verified owners recorded — everything an eviction needs except a readable manifest.
    @MainActor
    private func makeKeylessMirror(
        _ f: Fixture, owners: [String], now: Date
    ) async throws -> (service: HydrangeaService, connected: Set<String>) {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot,
            ownerDeviceID: { "self" },
            usageProvider: { (total: 100, counted: 100) },
            volumeFreeProvider: { 10_000_000_000 })
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .unassigned,
            unassignedSince: now.addingTimeInterval(-HydrangeaEvictionPlanner.graceInterval - 1),
            updatedAt: now))
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1, snapshotSeconds: 60, revision: 1))
        let connected: Set<String> = ["owner-a", "owner-b", "peer-a", "peer-b"]
        await service.replacePlacementRoster(.init(members: connected.sorted().map {
            HydrangeaPlacementPeerAdvertisement(
                deviceID: $0, canMirrorHydrangea: true, allCopies: false,
                alwaysOn: false, acceptsNewPlacements: true,
                advertisedRemainingBytes: 1_000_000_000)
        }))
        let policy = await service.storagePolicy()
        for owner in owners {
            await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: owner)
        }
        return (service, connected)
    }

    private var keylessInventory: HydrangeaStorageInventorySnapshot {
        HydrangeaStorageInventorySnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000_000_000), isComplete: true,
            ownedProjectUUIDs: [UUID()], openProjectUUIDs: [], sessions: [])
    }

    /// Session history, worktree snapshots and the lock stream are single-authority: their heads
    /// legitimately carry no writer. Demanding a per-head owner for *every* stream made one legacy
    /// nil-owner head of any kind zero out its lane and block eviction of the entire project on a
    /// key-less mirror — permanently, since no later pass can ever read the manifest either.
    @MainActor
    @Test func keylessMirrorEvictsDespiteLegacyNilOwnerSessionHeads() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, connected) = try await makeKeylessMirror(f, owners: ["owner-a"], now: now)
        let unheldKey = HydrangeaCrypto.ProjectKey.random()
        let history = try await putUnreadableHead(
            on: service, sealedWith: unheldKey, stream: .history, sessionID: "s-1",
            manifestOwner: "owner-a", headOwner: nil)
        let snapshot = try await putUnreadableHead(
            on: service, sealedWith: unheldKey, stream: .worktreeSnapshot, sessionID: "s-1",
            manifestOwner: "owner-a", headOwner: nil)
        #expect(service.custody.key(for: projectUUID) == nil)

        service.activateReplication(transport: .init(
            fetchHeads: { _, project in
                project == self.projectUUID ? [history, snapshot] : []
            },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let report = await service.runEvictionPass(
            inventory: keylessInventory, connectedPeers: connected, now: now,
            confirmationDeadline: 1)
        #expect(report.evicted?.projectUUID == projectUUID)
        #expect(report.errors.isEmpty)
    }

    /// A writer-discriminated lane on a key-less mirror has no manifest to prove its writer, but
    /// the verified-owner record the policy already holds is proof enough — it was written by a
    /// pass or a peer that *could* read one.
    @MainActor
    @Test func keylessMirrorEvictsADiscriminatedLaneWithARecordedOwner() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, connected) = try await makeKeylessMirror(f, owners: ["owner-a"], now: now)
        let lane = try await putUnreadableHead(
            on: service, sealedWith: HydrangeaCrypto.ProjectKey.random(), stream: .history,
            sessionID: nil, manifestOwner: "owner-a", headOwner: "owner-a")
        #expect(service.custody.key(for: projectUUID) == nil)

        service.activateReplication(transport: .init(
            fetchHeads: { _, project in project == self.projectUUID ? [lane] : [] },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let report = await service.runEvictionPass(
            inventory: keylessInventory, connectedPeers: connected, now: now,
            confirmationDeadline: 1)
        #expect(report.evicted?.projectUUID == projectUUID)
    }

    /// The fix does not make every lane evictable: a discriminated lane naming a writer nothing has
    /// ever verified still has no placement, so *that lane alone* keeps the project.
    @MainActor
    @Test func keylessMirrorKeepsADiscriminatedLaneWithNoProvableOwner() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, connected) = try await makeKeylessMirror(f, owners: ["owner-a"], now: now)
        let unheldKey = HydrangeaCrypto.ProjectKey.random()
        let proven = try await putUnreadableHead(
            on: service, sealedWith: unheldKey, stream: .history, sessionID: nil,
            manifestOwner: "owner-a", headOwner: "owner-a")
        let unprovable = try await putUnreadableHead(
            on: service, sealedWith: unheldKey, stream: .worktreeSnapshot, sessionID: nil,
            manifestOwner: "owner-c", headOwner: "owner-c")

        service.activateReplication(transport: .init(
            fetchHeads: { _, project in
                project == self.projectUUID ? [proven, unprovable] : []
            },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))
        let report = await service.runEvictionPass(
            inventory: keylessInventory, connectedPeers: connected, now: now,
            confirmationDeadline: 1)
        #expect(report.evicted == nil)
        #expect(report.kept.contains { $0.reason == .replicaSetEmpty })
        #expect(try await service.store.strictWriterHeads(projectUUID: projectUUID).count == 2)
    }

    // MARK: - Enrollment (honest inability, §17.6)

    @MainActor
    @Test func shallowCloneIsBlockedNotEnrolled() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // A shallow clone of the fixture repo — the §3 gate must refuse it, with a reason.
        let shallowPath = f.root.appendingPathComponent("shallow").path
        try await f.sh(
            ["clone", "--quiet", "--depth", "1", "file://\(f.repo)", shallowPath],
            in: f.root.path)

        let service = makeService(f)
        let blocked = HydrangeaService.ProjectInput(
            uuid: UUID(), displayName: "Blocked Project",
            rootPath: shallowPath, defaultBranch: "main")
        #expect(await service.enrollmentState(for: blocked) == .blocked(reason: "shallow clone"))
        let fine = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        #expect(await service.enrollmentState(for: fine) == .enrolled)

        // A blocked project produces nothing on tick.
        let session = HydrangeaService.SessionInput(
            sessionID: "blocked-1", worktreePath: shallowPath, branch: "main", baseSHA: nil,
            project: blocked)
        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: blocked.uuid).isEmpty)
    }

    // MARK: - Lock-authority succession (§17.3)

    @MainActor
    @Test func appendingToAForeignChainClaimsAuthorityAtTheNextGeneration() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)  // ownerDeviceID: "host-A"
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        _ = try service.custody.ensureKey(for: projectUUID)
        let ref = HydrangeaManifest.ProjectRef(uuid: projectUUID)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)

        // A chain opened by a device this host is not, and which is not on its mesh — the shape a
        // rotated host identity leaves behind. Its held lock is real state that must survive.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "ghost"),
            project: ref, ownerDeviceID: "ghost", generation: 1)
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(
                kind: .acquired, domainRef: "main", sessionID: "old", deviceID: "ghost",
                paths: ["Sources"]),
            project: ref, ownerDeviceID: "ghost", generation: 1)

        // This host now arbitrates locally (its `remoteAuthority` answered nil, per the node
        // suite) and records a grant. That append is what takes the chain over.
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "new"),
                paths: ["Tests"]),
            project: project)

        let head = try #require(await service.store.heads(projectUUID: projectUUID)[chainKey])
        #expect(head.ownerGeneration == 2)
        let manifest = try await service.store.manifest(
            id: head.manifestID, projectUUID: projectUUID)
        #expect(manifest?.ownerDeviceID == "host-A")

        // The cutover is clean, not destructive: the incumbent's held lock is still in the fold
        // (its events are chain ancestors, §10) alongside this host's new one.
        let fold = try #require(await service.lockFold(projectUUID: projectUUID))
        #expect(fold.generation == 2)
        #expect(fold.domains["main"]?.held["Sources"]?.sessionID == "old")
        #expect(fold.domains["main"]?.held["Tests"]?.sessionID == "new")

        // Claimed once, not once per append: a second event rides generation 2 rather than
        // bumping the fence again.
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .released, domain: LockDomain("main"), session: SessionID(rawValue: "new"),
                paths: ["Tests"]),
            project: project)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 2)
    }

    /// R15 (docs/AGENT_EVACUATION.md): a successor does not wait for its first grant to take over
    /// a departed authority's chain. It appends one inert `released` event, with no paths, which
    /// makes the claim at the next generation and changes nothing else.
    @MainActor
    @Test func aSuccessorsInertReleaseClaimsTheDepartedAuthoritysChainExactlyOnce() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)  // ownerDeviceID: "host-A", the successor
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        _ = try service.custody.ensureKey(for: projectUUID)
        let ref = HydrangeaManifest.ProjectRef(uuid: projectUUID)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)

        // The departed authority's chain, with a lock it still held when it left.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "departed"),
            project: ref, ownerDeviceID: "departed", generation: 1)
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(
                kind: .acquired, domainRef: "main", sessionID: "moved", deviceID: "departed",
                paths: ["Sources"]),
            project: ref, ownerDeviceID: "departed", generation: 1)
        let before = try #require(await service.lockFold(projectUUID: projectUUID))

        let inert = HydrangeaLockLedgerRecord(
            kind: .released, domain: LockDomain("main"), session: nil, paths: [])
        await service.appendLockEvent(inert, project: project)

        // authorityChanged(gen+1): the chain moved from generation 1 to 2, stamped by this host.
        let head = try #require(await service.store.heads(projectUUID: projectUUID)[chainKey])
        #expect(head.ownerGeneration == 2)
        let manifest = try await service.store.manifest(
            id: head.manifestID, projectUUID: projectUUID)
        #expect(manifest?.ownerDeviceID == "host-A")

        // Nothing else changed: the departed host's lock is in the fold as it was.
        let after = try #require(await service.lockFold(projectUUID: projectUUID))
        #expect(after.generation == 2)
        #expect(after.domains == before.domains)
        #expect(after.domains["main"]?.held["Sources"]?.sessionID == "moved")

        // Exactly once: a second inert event rides generation 2 instead of bumping the fence.
        await service.appendLockEvent(inert, project: project)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 2)
    }

    @MainActor
    @Test func appendingToThisHostsOwnChainDoesNotBumpTheGeneration() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        _ = try service.custody.ensureKey(for: projectUUID)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)

        // Bootstrap through the ordinary path, then append again across a "relaunch" (a second
        // service over the same store, so nothing is memoized).
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "s1"),
                paths: ["Sources"]),
            project: project)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 1)

        let relaunched = makeService(f)
        await relaunched.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "s2"),
                paths: ["Tests"]),
            project: project)
        // Same device ⇒ no succession: bumping here would be a self-inflicted fence churn that
        // resets `ledgerSeq` on every launch.
        #expect(
            await relaunched.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 1)
    }

    // MARK: - Key custody

    @Test func custodyPersistsAndRecoversViaEscrow() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = UUID()

        // Generate + persist; a fresh custody over the same root rereads the same key.
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let key = try custody.ensureKey(for: uuid)
        #expect(HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root).key(for: uuid) == key)
        // A mirror never mints: absent key + no escrow ⇒ nil.
        #expect(custody.key(for: UUID()) == nil)

        // Total-device-loss: a custody with no file but a recover closure (the iCloud
        // Keychain stand-in) recovers and re-caches to disk.
        let lostRoot = root.appendingPathComponent("replacement", isDirectory: true)
        let recovered = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: lostRoot, recover: { asked in asked == uuid ? key : nil })
        #expect(recovered.key(for: uuid) == key)
        // re-cached
        #expect(HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: lostRoot).key(for: uuid) == key)
    }

    @Test func escrowFailureSurfacesAndRetries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = UUID()
        final class EscrowBox: @unchecked Sendable {
            var fail = true
            var attempts = 0
        }
        let box = EscrowBox()
        struct EscrowDown: Error {}
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root,
            escrow: { _, _ in
                box.attempts += 1
                if box.fail { throw EscrowDown() }
            })

        _ = try custody.ensureKey(for: uuid)
        #expect(custody.escrowPending(for: uuid))  // enrolled anyway; chip says not escrowed
        box.fail = false
        _ = try custody.ensureKey(for: uuid)  // retried on next ensure
        #expect(!custody.escrowPending(for: uuid))
        #expect(box.attempts == 2)
    }

    // MARK: - Viewer snapshot (§12)

    /// The Hydrangea Viewer reads `storeSnapshot`, not the raw store — so a real produce pass must
    /// show up in it. This is the regression guard for the viewer having reported "no Copies
    /// stored on this Mac" while the store held thousands of shards.
    @MainActor
    @Test func storeSnapshotReportsWhatWasActuallyProduced() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tickSession(session)

        let snapshot = await service.storeSnapshot(peers: [])
        let project = try #require(snapshot.projects.first { $0.uuid == projectUUID })
        #expect(snapshot.projects.count == 1)
        #expect(!project.usage.isEmpty)
        #expect(project.usage.shardCount > 0)
        #expect(project.usage.manifestCount > 0)
        #expect(project.usage.bytes > 0)
        #expect(!project.keyMissing)
        #expect(snapshot.totalShards == project.usage.shardCount)
        #expect(snapshot.totalBytes == project.usage.bytes)
        // A tick produces the worktree + history streams, so heads back the usage numbers.
        #expect(!project.heads.isEmpty)
        #expect(project.heads.contains { $0.key.stream == .worktreeSnapshot })
    }

    /// An empty store is the *honest* empty state — distinguishable from the old hardcoded one
    /// only because it now moves when the store does (covered above).
    @MainActor
    @Test func storeSnapshotOfEmptyStoreIsEmpty() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let snapshot = await makeService(f).storeSnapshot(peers: [])
        #expect(snapshot.projects.isEmpty)
        #expect(snapshot.blocked.isEmpty)
        #expect(snapshot.totalShards == 0)
        #expect(snapshot.totalBytes == 0)
    }

    /// A repo Hydrangea can't shard is surfaced in the snapshot rather than silently missing —
    /// otherwise the viewer shows an unexplained gap where a project should be (§17.6).
    @MainActor
    @Test func storeSnapshotSurfacesBlockedProjects() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let shallowPath = f.root.appendingPathComponent("shallow").path
        try await f.sh(
            ["clone", "--quiet", "--depth", "1", "file://\(f.repo)", shallowPath],
            in: f.root.path)

        let service = makeService(f)
        let blockedUUID = UUID()
        _ = await service.enrollmentState(
            for: HydrangeaService.ProjectInput(
                uuid: blockedUUID, displayName: "Blocked Project",
                rootPath: shallowPath, defaultBranch: "main"))

        let snapshot = await service.storeSnapshot(peers: [])
        #expect(snapshot.blocked.map(\.uuid) == [blockedUUID])
        #expect(snapshot.blocked.first?.reason == "shallow clone")
    }

    /// Peer rows come from gossip, so a peer that has told us nothing must read as *unknown*
    /// (`reported == false`) rather than as a peer we've confirmed holds nothing — the viewer
    /// keys its "No Copies reported yet" wording (and its neutral tint) off exactly this.
    @MainActor
    @Test func storeSnapshotMarksSilentPeersUnreported() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tickSession(session)

        let snapshot = await service.storeSnapshot(peers: ["host-B"])
        let peer = try #require(snapshot.peers.first)
        #expect(peer.deviceID == "host-B")
        #expect(!peer.reported)
        #expect(peer.caughtUp == 0)
        #expect(peer.behind > 0)  // it covers none of the chains we hold
    }

    @Test func derivedLegacyUUIDIsStableAndWellFormed() {
        let a = HydrangeaService.derivedUUID(fromLegacyID: "legacy-project-id")
        let b = HydrangeaService.derivedUUID(fromLegacyID: "legacy-project-id")
        let c = HydrangeaService.derivedUUID(fromLegacyID: "other-project")
        #expect(a == b)
        #expect(a != c)
        // RFC 4122 version/variant bits so the value round-trips as a real UUID everywhere.
        #expect(a.uuidString.split(separator: "-")[2].first == "4")
    }

    // MARK: - Archive-time retirement (§7.4)

    /// `retireSession` is the seam the app's archive path calls. It must drop the anchor refs
    /// at the caller-supplied path AND forget the session's cadence bookkeeping, which is keyed
    /// by raw session ID and otherwise never pruned.
    @MainActor
    @Test func retireDropsAnchorRefsAndClearsPerSessionCadenceState() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(first != nil)
        let anchored = try await f.git.run(
            ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/wt"], in: f.sessionWT)
        #expect(anchored.ok)  // precondition: the refs this retire must reclaim exist

        await service.retireSession("svc-1", repoPath: f.sessionWT)

        for leaf in ["wt", "idx"] {
            let after = try await f.git.run(
                ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/\(leaf)"],
                in: f.sessionWT)
            #expect(after.ok == false)
        }
        // Cadence state forgotten: a plain tick at the SAME `now` that was just gated by the
        // cadence window now captures immediately, because `lastTicked` no longer has an entry.
        try f.write("work.txt", "edited after the retire\n", in: f.sessionWT)
        await service.tick(sessions: [session], now: startedAt)
        let second = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(second != first)
    }

    /// A produce already in flight when the retire lands must not undo it. The abort arm used to
    /// record a no-op and fall through to `cadences[sessionID] = cadence`, which put the session
    /// straight back in the wheel a moment after `retireSession` took it out — and nothing would
    /// ever have removed it again, because the chat is archived and no further tick reaches it.
    @MainActor
    @Test func aRetireDuringAnInFlightProduceLeavesNoCadenceEntry() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let arm = f.root.appendingPathComponent("arm").path
        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the first `commit-tree` AFTER the test arms it, so the warm-up tick below runs
        // to completion and only the second capture straddles the retire.
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "commit-tree" ] && [ -e "\(arm)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)

        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim), ownerDeviceID: { "host-A" })
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        #expect(await service.hasCadenceEntry(sessionID: "svc-1"))  // in the wheel

        _ = FileManager.default.createFile(atPath: arm, contents: Data())
        try f.write("work.txt", "more uncommitted work\n", in: f.sessionWT)
        let straggler = Task { @MainActor in
            await service.tick(sessions: [session], now: startedAt.addingTimeInterval(3600))
        }
        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await service.retireSession("svc-1", repoPath: f.sessionWT)
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)

        _ = FileManager.default.createFile(atPath: release, contents: Data())
        await straggler.value
        // The straggler saw `.abortedSessionRetired` and wrote nothing back.
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)
    }

    /// The window *before* the worktree capture even starts. `produce` ships the session-branch
    /// history first (the D1 coupling), and that packs and shards — long enough for a retire to
    /// land inside it. A baseline read at `snapshotWorktree`'s own entry would already include
    /// that retire and the capture would sail through every epoch check, re-anchoring a chat being
    /// put away; the baseline belongs at `produce`'s entry instead.
    @MainActor
    @Test func aRetireDuringTheHistoryCaptureStopsTheWorktreePass() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let arm = f.root.appendingPathComponent("arm").path
        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the first armed `pack-objects`. With the branch tip moved below, that is the
        // *history* pack — `snapshotHistory` runs before `snapshotWorktree` ever gets a turn.
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "pack-objects" ] && [ -e "\(arm)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)

        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim), ownerDeviceID: { "host-A" })
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let anchored = try await f.git.run(
            ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/wt"], in: f.sessionWT)
        #expect(anchored.ok)  // precondition: the warm-up pass anchored

        // Move the tip so the second pass has history to ship, and leave the worktree dirty so it
        // has a snapshot to take as well.
        try f.write("shipped.txt", "committed work\n", in: f.sessionWT)
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "--allow-empty", "-m", "move the tip"], in: f.sessionWT)
        try f.write("work.txt", "more uncommitted work\n", in: f.sessionWT)

        _ = FileManager.default.createFile(atPath: arm, contents: Data())
        let straggler = Task { @MainActor in
            await service.tick(sessions: [session], now: startedAt.addingTimeInterval(3600))
        }
        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Parked inside the history pack — the worktree capture has not begun.
        await service.retireSession("svc-1", repoPath: f.sessionWT)
        _ = FileManager.default.createFile(atPath: release, contents: Data())
        await straggler.value

        for leaf in ["wt", "idx"] {
            let after = try await f.git.run(
                ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/\(leaf)"],
                in: f.sessionWT)
            #expect(after.ok == false)  // not re-anchored by the straggling capture
        }
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)
    }

    /// Retiring a session that never produced must not throw or wedge the service.
    @MainActor
    @Test func retireOfAnUnknownSessionIsHarmless() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        await service.retireSession("never-seen", repoPath: f.repo)
        await service.retireSession("never-seen", repoPath: f.repo)

        // The service is still live and still produces for a real session.
        await service.tick(sessions: [session])
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        #expect(await service.store.heads(projectUUID: projectUUID)[key] != nil)
    }

    // MARK: - Stage 2a checkpoint transaction on the produce path (§10)

    private func worktreeKey(_ sessionID: String) -> HydrangeaStreamKey {
        HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
    }

    private func retentionLedgerURL(_ f: Fixture) -> URL {
        f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("retention-roots.json")
    }

    private func headsURL(_ f: Fixture) -> URL {
        f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
    }

    /// What the produce path now routes the worktree stream through: every head it writes carries
    /// an assertion the mesh can read, and the streams Stage 2a does not checkpoint keep saying
    /// nothing — which is the *maximal* reading, "unknown", and never the empty one.
    @MainActor
    @Test func tickedWorktreeHeadsCarryRetentionAndOtherStreamsDoNot() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let plain = try await makeSession(f)
        let native = f.root.appendingPathComponent("native.jsonl")
        try Data("line-1\n".utf8).write(to: native)
        let session = HydrangeaService.SessionInput(
            sessionID: plain.sessionID, worktreePath: plain.worktreePath, branch: plain.branch,
            baseSHA: plain.baseSHA, project: plain.project, nativeTranscriptURL: native,
            backendSessionID: "backend-1")
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"),
                session: SessionID(rawValue: "svc-1"), paths: ["Sources"]),
            project: session.project)
        let firstTick = Date(timeIntervalSince1970: 1_800_000_000)
        await service.tick(sessions: [session], now: firstTick)

        let heads = await service.store.heads(projectUUID: projectUUID)
        let head = try #require(heads[worktreeKey("svc-1")])
        #expect(head.retention?.v == HydrangeaHeadRetention.version)
        #expect(head.retention?.retainedRestoreRoots.isEmpty == true)
        for key in heads.keys where key.stream != .worktreeSnapshot {
            #expect(heads[key]?.retention == nil)
        }
        // The ledger is adopted on the way through, so the next pass never has to guess.
        #expect(FileManager.default.fileExists(atPath: retentionLedgerURL(f).path))
        let firstLedger = try #require(
            try await service.store.reconcileRetentionLedger(project: projectUUID))
        // Both worktree lanes and only those: the session's, and the project's own nil-session
        // root checkout, which the same pass now captures. A page for the root lane is the point
        // of capturing it — it is what a full-mode collector reads to tell a retained project
        // root from an abandoned session snapshot.
        #expect(
            Set(firstLedger.streams.map(\.key))
                == [worktreeKey("svc-1"), projectLaneKey(.worktreeSnapshot)])
        #expect(firstLedger.streams.allSatisfy { !$0.legacyWriterGap })

        // Move every non-worktree stream and run a second complete service pass. None may acquire
        // a page or a synthetic explicit-empty assertion merely because the worktree has a ledger.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "--allow-empty", "-m", "advance history"], in: f.sessionWT)
        try f.write("after.txt", "second worktree capture\n", in: f.sessionWT)
        try Data("line-1\nline-2\n".utf8).write(to: native)
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .released, domain: LockDomain("main"),
                session: SessionID(rawValue: "svc-1"), paths: ["Sources"]),
            project: session.project)
        await service.tick(sessions: [session], now: firstTick.addingTimeInterval(3600))

        let secondHeads = await service.store.heads(projectUUID: projectUUID)
        for key in secondHeads.keys where key.stream != .worktreeSnapshot {
            #expect(secondHeads[key]?.retention == nil)
        }
        let secondLedger = try #require(
            try await service.store.reconcileRetentionLedger(project: projectUUID))
        #expect(
            Set(secondLedger.streams.map(\.key))
                == [worktreeKey("svc-1"), projectLaneKey(.worktreeSnapshot)])
        #expect(secondLedger.streams.allSatisfy { !$0.legacyWriterGap })
    }

    /// The produce path's half of the mirror contract: when a tick checkpoints, the head it
    /// announces *names* the segment it just cut loose, and every head after it keeps naming it.
    /// The announcement is the only channel a mirror has — it never runs this seam — so a pin
    /// that stayed local would leave every other member free to reclaim a restore point this one
    /// is deliberately holding.
    @MainActor
    @Test func aCheckpointedTickAdvertisesTheSeveredRootOnEveryHeadAfterIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])
        let wtKey = worktreeKey("svc-1")
        let firstID = try #require(
            await service.store.heads(projectUUID: projectUUID)[wtKey]?.manifestID)

        // Plant the shape a build predating the vocabulary leaves behind — a head that asserts
        // nothing, and no ledger — because an unknown chain is what forces the next tick to cut a
        // checkpoint, and a checkpoint is what severs a segment in the first place.
        let planted = try JSONDecoder()
            .decode([HydrangeaHead].self, from: Data(contentsOf: headsURL(f)))
            .map { head -> HydrangeaHead in
                guard head.key == wtKey else { return head }
                return HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing, retention: nil)
            }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(planted).write(to: headsURL(f), options: .atomic)
        try FileManager.default.removeItem(at: retentionLedgerURL(f))

        // A live service caches both files, so the planted state is only visible to a fresh one —
        // which is also the honest fixture: this is what a restart onto an older store looks like.
        let restarted = makeService(f)
        try f.write("work.txt", "edited after the downgrade\n", in: f.sessionWT)
        await restarted.tickSession(session)
        let checkpoint = try #require(
            await restarted.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(checkpoint.manifestID != firstID)
        #expect(checkpoint.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            checkpoint.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == checkpoint.manifestID)

        try f.write("work.txt", "an ordinary edit on the new segment\n", in: f.sessionWT)
        await restarted.tickSession(session)
        let chained = try #require(await restarted.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(chained.manifestID != checkpoint.manifestID)
        #expect(chained.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            chained.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == checkpoint.manifestID)
    }

    /// A ledger this member cannot read is not an empty one, so the capture throws rather than
    /// writing a head whose retention never reached disk. `produce` absorbs that exactly as it has
    /// always absorbed a git failure: a quiet no-op tick with ordinary backoff — nothing
    /// announced, no head moved, chain untouched — and the very next turn boundary after the
    /// ledger is readable again captures normally. It backs off; it does not wedge.
    @MainActor
    @Test func anUnreadableRetentionLedgerTicksAsANoOpWithoutAdvancing() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])

        let wtKey = worktreeKey("svc-1")
        let before = try #require(await service.store.heads(projectUUID: projectUUID)[wtKey])
        // An unrecognised vocabulary version: readable JSON this member must not interpret.
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: retentionLedgerURL(f), options: .atomic)

        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }
        try f.write("work.txt", "edited while the ledger is unreadable\n", in: f.sessionWT)
        // A turn boundary, so the cadence gate cannot be mistaken for the reason nothing moved.
        await service.tickSession(session)
        #expect(await service.store.heads(projectUUID: projectUUID)[wtKey] == before)
        #expect(!announced.contains(wtKey))

        try FileManager.default.removeItem(at: retentionLedgerURL(f))
        await service.tickSession(session)
        let after = try #require(await service.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(after.snapshotSeq == before.snapshotSeq + 1)
        #expect(after.retention?.v == HydrangeaHeadRetention.version)
        #expect(announced.contains(wtKey))
    }

    /// A producing pass that finds the owner identity unresolved skips and counts; it never traps.
    /// The node guards on the provider, but a transports restart can invalidate it between that
    /// guard and the stamp — 0.8.1 (996) trapped there.
    @MainActor
    @Test func unresolvedOwnerSkipsProductionUntilResolved() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let resolver = ProductionOwnerResolver()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { resolver.value() })
        let session = try await makeSession(f)

        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: projectUUID).isEmpty)
        #expect(service.productionSkippedWithoutOwner == 1)
        #expect(service.lastProductionSkip?.entry == "tick")
        #expect(await service.produceBaseHistoryNow(session.project) == nil)
        #expect(service.productionSkippedWithoutOwner == 2)

        resolver.install("host-A")
        await service.tickSession(session)
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)
        #expect(service.productionSkippedWithoutOwner == 2)
    }

    // MARK: - Project content, materialization readiness, the dispatch barrier

    private func makeProject(_ f: Fixture) -> HydrangeaService.ProjectInput {
        HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project", rootPath: f.repo,
            defaultBranch: "main")
    }

    /// One of the project's two nil-session lanes, by its bare stream key.
    private func projectLaneKey(_ stream: HydrangeaStreamKind) -> HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: stream, sessionID: nil)
    }

    /// A manifest chain walked back to its parentless start, returned oldest first.
    @MainActor
    private func chain(
        _ service: HydrangeaService, from manifestID: String
    ) async throws -> [(id: String, manifest: HydrangeaManifest)] {
        var walked: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = manifestID
        while let id = cursor {
            guard let manifest = try await service.store.manifest(
                id: id, projectUUID: projectUUID)
            else { break }
            walked.append((id: id, manifest: manifest))
            cursor = manifest.parentManifest
        }
        return walked.reversed()
    }

    /// A project's content is not a function of whether a chat happens to be open on it. With no
    /// session at all, an admitted enrolled project still publishes both nil-session lanes —
    /// which is the premise a pin rests on: the user pulls, switches branch, or edits in another
    /// editor, and a dispatch has to be able to promise *that* state.
    @MainActor
    @Test func anAdmittedProjectProducesBothLanesWithNoSessionAtAll() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }

        await service.tick(sessions: [], projects: [makeProject(f)])

        let heads = await service.store.heads(projectUUID: projectUUID)
        #expect(heads[projectLaneKey(.history)] != nil)
        #expect(heads[projectLaneKey(.worktreeSnapshot)] != nil)
        // Nothing session-scoped: there was no session to scope anything to.
        #expect(heads.keys.allSatisfy { $0.sessionID == nil })
        #expect(Set(announced) == Set(heads.keys))
    }

    /// The project pass has a cadence of its own, separate from every session's: a quiet project
    /// backs off, and project activity clears the gate immediately rather than waiting out the
    /// backoff a run of quiet ticks accumulated.
    @MainActor
    @Test func aQuietProjectIsGatedUntilProjectActivityResetsIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [], projects: [project], now: start)
        let first = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.worktreeSnapshot)])

        try f.write("later.txt", "an edit the cadence gate must hold back\n", in: f.repo)
        await service.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(1))
        #expect(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.worktreeSnapshot)]
                == first)

        service.noteProjectActivity(projectUUID: projectUUID)
        await service.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(2))
        let second = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.worktreeSnapshot)])
        #expect(second.snapshotSeq == first.snapshotSeq + 1)
    }

    /// A first project-content pass emits a parentless marked `full` baseline. Unmarked is not a
    /// weaker marking, it is no marking: nothing recorded what the pack negated, so nothing can
    /// reconstruct what it omits.
    @MainActor
    @Test func firstProjectProductionEmitsAParentlessMarkedFullBaseline() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)

        await service.tick(sessions: [], projects: [makeProject(f)])

        let head = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])
        let walked = try await chain(service, from: head.manifestID)
        let base = try #require(walked.first?.manifest)
        #expect(base.parentManifest == nil)
        #expect(base.historySegment?.coverage == .full)
        #expect(base.historySegment?.index == 0)
        // Project-history manifests carry the FULL ref, never the short branch name.
        #expect(base.branch == "refs/heads/main")
        #expect(base.sessionID == nil)
        #expect(walked.allSatisfy { $0.manifest.historySegment != nil })
        #expect(walked.last?.id == head.manifestID)
    }

    /// An old unmarked local chain — this very device's own, and very probably complete — is
    /// explicitly not a base. The pass reseeds a parentless marked group rather than extending
    /// it, and the planted head is severed rather than chained onto.
    @MainActor
    @Test func anUnmarkedLocalChainIsReseededRatherThanExtended() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let planted = try await putProjectHistoryHead(
            on: service, owner: "host-A", generation: 1, seq: 1)

        await service.tick(sessions: [], projects: [makeProject(f)])

        let head = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])
        #expect(head.manifestID != planted.manifestID)
        let walked = try await chain(service, from: head.manifestID)
        #expect(walked.first?.manifest.parentManifest == nil)
        #expect(walked.first?.manifest.historySegment?.coverage == .full)
        #expect(!walked.contains { $0.id == planted.manifestID })
    }

    /// Switching branches appends to the one nil-session project-history lane. A second branch is
    /// a second group in the same chain, never a second namespace: the lane is keyed by project
    /// and writer, never by whatever happens to be checked out.
    @MainActor
    @Test func aBranchSwitchAppendsToTheSameProjectHistoryLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [], projects: [project], now: start)
        let before = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])
        let namespaceBefore = Set(await service.store.heads(projectUUID: projectUUID).keys)

        try await f.sh(["switch", "--quiet", "-c", "feature"], in: f.repo)
        try f.write("feature.txt", "work that only exists on feature\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "feature work"], in: f.repo)
        service.noteProjectActivity(projectUUID: projectUUID)
        await service.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(1))

        let after = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])
        #expect(Set(await service.store.heads(projectUUID: projectUUID).keys) == namespaceBefore)
        #expect(after.snapshotSeq > before.snapshotSeq)
        let walked = try await chain(service, from: after.manifestID)
        #expect(walked.contains { $0.id == before.manifestID })
        #expect(walked.first?.manifest.parentManifest == nil)
        #expect(walked.last?.manifest.branch == "refs/heads/feature")
    }

    /// No origin negative, for every enrolled project-scoped lane. The proof is a *virgin*
    /// repository — no remote, no objects beyond its own empty init, nothing fetchable — that
    /// applies the closure and resolves every tip the pin promised, with the whole object graph
    /// reachable from those tips already present.
    ///
    /// The assertion is deliberately about *objects*, not refs: applying a project history lands
    /// the history and proves its connectivity, and naming branches in the destination is the
    /// materialization step's job, not this one's. A pinned branch is therefore a promise that
    /// this commit is here and complete, which is exactly what a receiver with no origin to fall
    /// back on needs to be told.
    @MainActor
    @Test func aProjectPinAppliesIntoARepositoryThatNeverSawTheOrigin() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        try await f.sh(["switch", "--quiet", "-c", "feature"], in: f.repo)
        try f.write("feature.txt", "work that only exists on feature\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "feature work"], in: f.repo)
        await service.tick(sessions: [], projects: [project])

        let pin = try await service.captureProjectForDispatch(project)
        #expect(pin.branches.map(\.ref) == ["refs/heads/main", "refs/heads/feature"])

        let virgin = f.root.appendingPathComponent("virgin").path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: virgin), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: virgin)
        #expect(try await f.sh(["remote"], in: virgin).isEmpty)

        let custody = service.custody
        let restore = HydrangeaRestore(
            store: service.store, keyProvider: { custody.key(for: $0) })
        try await restore.applyProjectHistory(pin, repoPath: virgin)
        for branch in pin.branches {
            let resolved = try await f.sh(
                ["rev-parse", "--verify", "\(branch.tipSHA)^{commit}"], in: virgin)
            #expect(resolved == branch.tipSHA)
        }
        // Nothing reachable from the promised tips is missing, in a repository that has no other
        // way to obtain it.
        let traversal = try await f.sh(
            ["rev-list", "--objects", "--no-object-names", "--missing=print"]
                + pin.branches.map(\.tipSHA), in: virgin)
        #expect(!traversal.contains("?"))
        #expect(!traversal.isEmpty)
    }

    /// Before per-writer lanes every device appended to one shared project history head, so this
    /// writer's legacy chain can run through another writer's manifests. That is still a readable
    /// legacy lane owed a parentless reseed — refusing it as unreadable left the project with no
    /// pin at all, and every chat dispatched for it fell back to a git clone.
    @MainActor
    @Test func aLegacyLaneWithAnotherWritersAncestryIsReseededForDispatch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        let foreign = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 1, owner: "host-B")
        let own = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 2, parent: foreign.manifestID)
        await service.tick(sessions: [], projects: [project])

        let pin = try await service.captureProjectForDispatch(project)
        #expect(pin.history.writerDeviceID == "host-A")
        #expect(service.projectContentDiagnostics[projectUUID] == nil)
        let lane = try await chain(service, from: pin.history.manifestID)
        #expect(!lane.contains { $0.id == own.manifestID || $0.id == foreign.manifestID })
        #expect(lane.first?.manifest.historySegment?.coverage == .full)
    }

    /// A validated base plus a root head returns an exact same-writer pin: every coordinate names
    /// this device's own lane at this device's own epoch, and the head branch and tip are the
    /// ones the capture barrier settled on rather than whatever the lane drifted to afterwards.
    @MainActor
    @Test func aValidBaseAndRootHeadReturnAnExactSameWriterPin() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])

        let pin = try await service.captureProjectForDispatch(project)
        let heads = await service.store.heads(projectUUID: projectUUID)
        let history = try #require(heads[projectLaneKey(.history)])
        let root = try #require(heads[projectLaneKey(.worktreeSnapshot)])
        let tip = try await f.sh(["rev-parse", "HEAD"], in: f.repo)

        #expect(pin.sourceDeviceID == "host-A")
        #expect(pin.projectUUID == projectUUID)
        #expect(pin.history.writerDeviceID == "host-A")
        #expect(pin.rootCheckout.writerDeviceID == "host-A")
        #expect(pin.history.stream == .history)
        #expect(pin.rootCheckout.stream == .worktreeSnapshot)
        #expect(pin.history.manifestID == history.manifestID)
        #expect(pin.rootCheckout.manifestID == root.manifestID)
        #expect(pin.history.ownerGeneration == history.ownerGeneration)
        #expect(pin.rootCheckout.ownerGeneration == pin.history.ownerGeneration)
        #expect(pin.history.snapshotSeq == history.snapshotSeq)
        #expect(pin.rootCheckout.snapshotSeq == root.snapshotSeq)
        // The root manifest stores the SHORT branch name; the pin repeats it verbatim.
        #expect(pin.headBranch == "main")
        #expect(pin.headTipSHA == tip)
        #expect(pin.branches == [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)])
    }

    /// Install a clean filter that appends a fresh nonce to `flaky.txt` every time git hashes it.
    ///
    /// This is a working tree that provably will not sit still, with no sleeping and no racing:
    /// porcelain v2 prints HEAD's and the index's blob hashes — never the working file's — so its
    /// bytes are *identical* across observations, while every fresh-validation `add -A` re-runs
    /// the filter through an index with no stat cache and produces a different tree. Only the
    /// independent tree build can catch this.
    ///
    /// Seam T6 (H3, section 3.12.7): the filter is written into the repository's own config (`<C>/config`) and carried
    /// into the SDK's profile only inside the seam, so the caller wraps every SDK call that must see it (here the
    /// capture) in `HostGitHardening.$testCarriesRepositoryFilters` (integration finding I4).
    private func installUnstableWorkingTree(_ f: Fixture) async throws {
        try await installUnstableWorkingTreeBody(f)
    }

    private func installUnstableWorkingTreeBody(_ f: Fixture) async throws {
        let script = f.root.appendingPathComponent("nonce-filter.sh")
        try Data("#!/bin/sh\ncat\nod -An -N16 -tx1 /dev/urandom\n".utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
        try f.write(".gitattributes", "flaky.txt filter=nonce\n", in: f.repo)
        try f.write("flaky.txt", "stable in the index\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "a file whose clean filter never agrees"], in: f.repo)
        // Into `<C>/config` directly, as a user's own git would write it: through the SDK runner the key would land in
        // the profile's `S/config` only (a `filter.**` key is never replayed) and the next refresh would drop it.
        let config = try FileHandle(forWritingTo: URL(fileURLWithPath: f.repo).appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[filter \"nonce\"]\n\tclean = \"\(script.path)\"\n".utf8))
        try config.close()
        // Arbitrary refs are not logged by default, and the root anchor is what counts attempts.
        try await f.sh(["config", "core.logAllRefUpdates", "always"], in: f.repo)
        // The filter only runs where git must re-hash, so the index's stat cache has to miss.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: URL(fileURLWithPath: f.repo)
                .appendingPathComponent("flaky.txt").path)
    }

    /// How many times the root lane's working-tree anchor has been written. The anchor moves once
    /// per capture attempt, before the second observation decides whether that attempt stands, so
    /// its reflog is an exact count of attempts — no instrumentation in the production path.
    private func rootAnchorWrites(_ f: Fixture) async throws -> Int {
        let result = try await f.git.run(
            [
                "reflog", "show",
                "refs/nucleic/carbon/root-checkout/\(projectUUID.uuidString)/wt",
            ], in: f.repo)
        guard result.ok else { return 0 }
        return result.stdout.split(whereSeparator: \.isNewline).count
    }

    /// A working tree that will not sit still is refused, never published. The barrier runs the
    /// whole sequence three times — the initial attempt plus exactly two retries — and then
    /// answers `captureBusy`, leaving the root lane exactly where it was with nothing announced.
    @MainActor
    @Test func aWorkingTreeThatWillNotSitStillRetriesTwiceThenReportsBusy() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let before = try #require(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.worktreeSnapshot)])

        try await installUnstableWorkingTree(f)
        let baseline = try await rootAnchorWrites(f)
        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }

        // Seam T6 over the capture, the only SDK work that must see the repository's filter (finding I4).
        #if DEBUG
        await HostGitHardening.$testCarriesRepositoryFilters.withValue(true) {
            await #expect(throws: HydrangeaProjectCaptureError.captureBusy) {
                try await service.captureProjectForDispatch(project)
            }
        }
        #else
        await #expect(throws: HydrangeaProjectCaptureError.captureBusy) {
            try await service.captureProjectForDispatch(project)
        }
        #endif

        #expect(try await rootAnchorWrites(f) - baseline == 3)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[projectLaneKey(.worktreeSnapshot)]
                == before)
        #expect(!announced.contains(projectLaneKey(.worktreeSnapshot)))
    }

    /// The gates the service itself owns, each answered with a typed cause a dispatch caller can
    /// branch on rather than a string it would have to parse.
    @MainActor
    @Test func theServiceOwnedDispatchRefusalsAreTyped() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)

        // Never ticked: not in the latest admitted active inventory.
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.notAdmitted)) {
            try await service.captureProjectForDispatch(project)
        }

        await service.tick(sessions: [], projects: [project])
        // Admitted, enrolled and keyed — but with no fence the waiting reader lease this barrier
        // rests on cannot be taken, and a capture nothing arbitrates is not a capture.
        #expect(service.projectMutationFence == nil)
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.fenceUnavailable)) {
            try await service.captureProjectForDispatch(project)
        }

        service.projectMutationFence = HydrangeaProjectMutationFence()
        _ = try await service.captureProjectForDispatch(project)

        // A project value that differs from the admitted one is a different project, even at the
        // same UUID: the pin would otherwise promise a root path or default branch nobody admitted.
        let renamed = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Renamed", rootPath: f.repo, defaultBranch: "main")
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.notAdmitted)) {
            try await service.captureProjectForDispatch(renamed)
        }
    }

    /// Repository shapes a pin could not honestly reproduce, probed fresh rather than read out of
    /// the enrollment cache — that cache holds a human-readable reason, and this caller is owed a
    /// cause it can act on.
    @MainActor
    @Test func anUnreproducibleRepositoryShapeIsRefusedByShape() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        try f.write("second.txt", "so a depth-1 clone truncates something\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "second"], in: f.repo)
        try await f.sh(["config", "uploadpack.allowfilter", "true"], in: f.repo)
        let origin = "file://" + f.repo

        func refusal(_ rootPath: String) async -> HydrangeaProjectCaptureError.Ineligibility? {
            let project = HydrangeaService.ProjectInput(
                uuid: projectUUID, displayName: "Test Project", rootPath: rootPath,
                defaultBranch: "main")
            await service.tick(sessions: [], projects: [project])
            do {
                _ = try await service.captureProjectForDispatch(project)
                return nil
            } catch let error as HydrangeaProjectCaptureError {
                guard case .ineligible(let cause) = error else { return nil }
                return cause
            } catch {
                return nil
            }
        }

        let shallow = f.root.appendingPathComponent("shallow").path
        try await f.sh(["clone", "--quiet", "--depth", "1", origin, shallow], in: f.root.path)
        #expect(await refusal(shallow) == .shallowRepository)

        let partial = f.root.appendingPathComponent("partial").path
        try await f.sh(
            ["clone", "--quiet", "--filter=blob:none", origin, partial], in: f.root.path)
        #expect(await refusal(partial) == .partialClone)

        // A root `.gitattributes` wiring the lfs filter: pointer files are not the content, so a
        // pin over them promises bytes this device cannot hand over.
        try f.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n", in: f.repo)
        #expect(await refusal(f.repo) == .gitLFS)
    }

    /// The refusals the capture barrier itself raises reach the dispatch caller unchanged, in the
    /// barrier's own order: a detached HEAD before an in-progress operation, and an in-progress
    /// operation before an unmerged index.
    @MainActor
    @Test func aCheckoutTheBarrierRefusesSurfacesItsTypedCause() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        try f.write("second.txt", "a second commit to bisect over\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "second"], in: f.repo)
        await service.tick(sessions: [], projects: [project])

        try await f.sh(["switch", "--quiet", "--detach", "HEAD"], in: f.repo)
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.detachedHEAD)) {
            try await service.captureProjectForDispatch(project)
        }
        try await f.sh(["switch", "--quiet", "main"], in: f.repo)

        // `git bisect start` does not detach HEAD, and it writes its markers into this worktree's
        // own git directory — which is exactly why the state probe must read that directory.
        try await f.sh(["bisect", "start"], in: f.repo)
        await #expect(
            throws: HydrangeaProjectCaptureError.ineligible(.operationInProgress("bisect"))
        ) {
            try await service.captureProjectForDispatch(project)
        }
        try await f.sh(["bisect", "reset"], in: f.repo)

        // Stage 1/2/3 entries with no MERGE_HEAD: an unmerged index on its own, which a root
        // capture may never collapse into a single staged tree.
        let blob = try await f.sh(["rev-parse", "HEAD:README.md"], in: f.repo)
        let indexInfo = f.root.appendingPathComponent("index-info")
        try Data(
            (1...3).map { "100644 \(blob) \($0)\tconflict.txt\n" }.joined().utf8
        ).write(to: indexInfo)
        let staged = try await f.git.runRedirected(
            ["update-index", "--index-info"], in: f.repo, stdinFile: indexInfo)
        #expect(staged.ok)
        await #expect(throws: HydrangeaProjectCaptureError.ineligible(.unmergedIndex)) {
            try await service.captureProjectForDispatch(project)
        }
    }

    // MARK: - The project-content policy gate, reseed pacing, promised refs

    /// A full clone of the fixture repo: an ordinary project with an origin, which is exactly
    /// what the shipping `.localOnlyProjects` policy holds back and what the all-enrolled slice
    /// will admit. Full, not shallow or filtered, so nothing but the policy can refuse it.
    private func makeClonedProject(_ f: Fixture) async throws -> HydrangeaService.ProjectInput {
        let clone = f.root.appendingPathComponent("clone").path
        try await f.sh(["clone", "--quiet", "file://" + f.repo, clone], in: f.root.path)
        try await f.sh(["config", "user.name", "Fixture"], in: clone)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: clone)
        try await f.sh(["config", "commit.gpgsign", "false"], in: clone)
        try await f.sh(["config", "tag.gpgsign", "false"], in: clone)
        return HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Cloned Project", rootPath: clone,
            defaultBranch: "main")
    }

    /// Another local-only project with its own repository and UUID, for the passes that have to
    /// rotate a scarce budget between several projects.
    private func makeSideProject(
        _ f: Fixture, named name: String, uuid: UUID
    ) async throws -> HydrangeaService.ProjectInput {
        let path = f.root.appendingPathComponent(name).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: path)
        try await f.sh(["config", "user.name", "Fixture"], in: path)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: path)
        try await f.sh(["config", "commit.gpgsign", "false"], in: path)
        try await f.sh(["config", "tag.gpgsign", "false"], in: path)
        try f.write("README.md", "\(name)\n", in: path)
        try await f.sh(["add", "-A"], in: path)
        try await f.sh(["commit", "--allow-empty", "-m", "init"], in: path)
        return HydrangeaService.ProjectInput(
            uuid: uuid, displayName: name, rootPath: path, defaultBranch: "main")
    }

    /// Plant an unmarked project-history head — the pre-slice-2 shape, which is never proof of a
    /// base and therefore always owes a reseed. `parent` chains it onto an existing marked chain,
    /// which is how a lane can owe a reseed while its branch cache is still reachable from the
    /// head, and so still trusted.
    @MainActor
    @discardableResult
    private func plantUnmarkedHead(
        on service: HydrangeaService, projectUUID uuid: UUID, seq: UInt64,
        parent: String? = nil, owner: String = "host-A", generation: UInt64 = 1
    ) async throws -> HydrangeaHead {
        let key = try service.custody.ensureKey(for: uuid)
        let manifest = HydrangeaManifest(
            project: .init(uuid: uuid), stream: .history, sessionID: nil,
            ownerDeviceID: owner, ownerGeneration: generation, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: [], createdAtMs: seq)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: uuid)
        let head = manifest.head(manifestID: sealed.id)
        try await service.store.advanceHead(head)
        return head
    }

    /// Any project's nil-session history chain, oldest first.
    @MainActor
    private func historyChain(
        _ service: HydrangeaService, projectUUID uuid: UUID
    ) async throws -> [(id: String, manifest: HydrangeaManifest)] {
        let key = HydrangeaStreamKey(projectUUID: uuid, stream: .history, sessionID: nil)
        guard let head = await service.store.heads(projectUUID: uuid)[key] else { return [] }
        var walked: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = head.manifestID
        while let id = cursor {
            guard let manifest = try await service.store.manifest(id: id, projectUUID: uuid)
            else { break }
            walked.append((id: id, manifest: manifest))
            cursor = manifest.parentManifest
        }
        return walked.reversed()
    }

    /// The start of each capture group in a chain, oldest first — the manifests
    /// ``HydrangeaService`` reads a ref and its coverage off when it proves a pin.
    private func groupStarts(
        _ chain: [(id: String, manifest: HydrangeaManifest)]
    ) -> [(id: String, manifest: HydrangeaManifest)] {
        chain.filter { $0.manifest.historySegment?.index == 0 }
    }

    /// A cloned project is held back by the shipping content policy, and held back *honestly*:
    /// it keeps exactly the legacy origin-negated base it has always had, publishes no root
    /// checkout, never becomes materialization-ready however many passes run, and refuses a
    /// dispatch with a cause naming the policy rather than inventing a pin.
    ///
    /// This is also the negative half of the readiness rule. What this device holds for a cloned
    /// project is a thin pack negated against `origin/<default>`: objects a receiving device was
    /// never promised and may have no way to fetch. An origin-dependent chain is not a base, so
    /// no number of ticks may turn it into one.
    @MainActor
    @Test func anExplicitLocalOnlyPolicyRetainsTheLegacyOverride() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        service.projectContentPolicy = .localOnlyProjects
        let project = try await makeClonedProject(f)
        #expect(service.projectContentPolicy == .localOnlyProjects)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [], projects: [project], now: start)
        service.noteProjectActivity(projectUUID: projectUUID)
        await service.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(1))

        let chain = try await historyChain(service, projectUUID: projectUUID)
        let base = try #require(chain.first?.manifest)
        #expect(base.project.localOnly == false)
        // The legacy single-pack shape: no segment metadata, because nothing recorded what the
        // pack negated — which is precisely why it cannot be a base.
        #expect(chain.allSatisfy { $0.manifest.historySegment == nil })
        #expect(base.branch == "refs/heads/main")
        // No root checkout at all. The root lane is the new path's, and this project is not on it.
        #expect(
            await service.store.heads(projectUUID: projectUUID)[
                projectLaneKey(.worktreeSnapshot)] == nil)
        // Never ready, with a reason that can be read off rather than inferred from silence.
        let diagnostic = try #require(service.projectContentDiagnostics[projectUUID])
        #expect(diagnostic.contains("policy"))
        await #expect(
            throws: HydrangeaProjectCaptureError.ineligible(.projectContentPolicyExcluded)
        ) {
            try await service.captureProjectForDispatch(project)
        }

        // The release fence rides the same legacy chain rather than half of a new one.
        let fenced = try #require(await service.produceBaseHistoryNow(project))
        let fencedManifest = try #require(
            try await service.store.manifest(
                id: fenced.manifestID, projectUUID: projectUUID))
        #expect(fencedManifest.historySegment == nil)
    }

    /// Flipping the policy to `.allEnrolledProjects` — what the all-enrolled slice will ship — is
    /// the whole switch: the same cloned project takes the marked-`full` path, publishes the root
    /// checkout, and yields a dispatch pin.
    @MainActor
    @Test func aClonedProjectUsesAllEnrolledContentByDefault() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = try await makeClonedProject(f)
        #expect(service.projectContentPolicy == .allEnrolledProjects)
        try await f.sh(["switch", "--quiet", "-c", "feature"], in: project.rootPath)
        try f.write("feature.txt", "feature history\n", in: project.rootPath)
        try await f.sh(["add", "-A"], in: project.rootPath)
        try await f.sh(["commit", "--allow-empty", "-m", "feature history"], in: project.rootPath)

        await service.tick(sessions: [], projects: [project])

        let chain = try await historyChain(service, projectUUID: projectUUID)
        let base = try #require(chain.first?.manifest)
        #expect(base.project.localOnly == false)
        #expect(base.parentManifest == nil)
        #expect(base.historySegment?.coverage == .full)
        #expect(groupStarts(chain).map(\.manifest.branch) == [
            "refs/heads/main", "refs/heads/feature",
        ])
        #expect(
            await service.store.heads(projectUUID: projectUUID)[
                projectLaneKey(.worktreeSnapshot)] != nil)
        #expect(service.projectContentDiagnostics[projectUUID] == nil)

        let pin = try await service.captureProjectForDispatch(project)
        #expect(pin.branches.map(\.ref) == ["refs/heads/main", "refs/heads/feature"])
    }

    @MainActor
    @Test func aClonedProjectRefCarriesOnlyASanitizedForgeURL() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = try await makeClonedProject(f)
        try await f.sh([
            "remote", "set-url", "origin",
            "https://user:token@forge.enterprise.test:8443/team/repo.git?secret=value#fragment",
        ], in: project.rootPath)

        await service.tick(sessions: [], projects: [project])

        let chain = try await historyChain(service, projectUUID: projectUUID)
        let published = try #require(chain.first?.manifest.project.cloneURL)
        #expect(published == "https://forge.enterprise.test:8443/team/repo.git")
        #expect(!published.contains("user"))
        #expect(!published.contains("token"))
        #expect(!published.contains("secret"))

        // The manifest ref is cached, so a remote edit becomes publishable only after the same
        // project-activity boundary which makes its content immediately due.
        try await f.sh([
            "remote", "set-url", "origin", "ssh://second@forge.example/new/repo.git?key=gone",
        ], in: project.rootPath)
        service.noteProjectActivity(projectUUID: projectUUID)
        try f.write("after-remote.txt", "changed remote\n", in: project.rootPath)
        try await f.sh(["add", "-A"], in: project.rootPath)
        try await f.sh(["commit", "--allow-empty", "-m", "change after remote"], in: project.rootPath)
        await service.tick(sessions: [], projects: [project])
        let refreshed = try #require(
            (try await historyChain(service, projectUUID: projectUUID)).last?
                .manifest.project.cloneURL)
        #expect(refreshed == "ssh://forge.example/new/repo.git")

        // A missing remote, a local file transport, and malformed network syntax all remain
        // absent rather than publishing a machine-local path or unusable fallback.
        let noOrigin = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: noOrigin.root) }
        let noOriginService = makeService(noOrigin)
        await noOriginService.tick(sessions: [], projects: [makeProject(noOrigin)])
        #expect(
            try await historyChain(noOriginService, projectUUID: projectUUID)
                .first?.manifest.project.cloneURL == nil)

        let local = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: local.root) }
        let localService = makeService(local)
        let localProject = try await makeClonedProject(local)
        await localService.tick(sessions: [], projects: [localProject])
        #expect(
            try await historyChain(localService, projectUUID: projectUUID)
                .first?.manifest.project.cloneURL == nil)

        let malformed = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: malformed.root) }
        let malformedService = makeService(malformed)
        let malformedProject = try await makeClonedProject(malformed)
        try await malformed.sh(
            ["remote", "set-url", "origin", "https:///missing-host.git"],
            in: malformedProject.rootPath)
        await malformedService.tick(sessions: [], projects: [malformedProject])
        #expect(
            try await historyChain(malformedService, projectUUID: projectUUID)
                .first?.manifest.project.cloneURL == nil)
    }

    /// h3-sdk-int-3 (the supervisor's decision: a remote's URL is read under the profile): the manifest's project ref
    /// (`HydrangeaService.projectRef`, `remote get-url origin` for `cloneURL`, and `TransferGitProbe.repoIdentity` for
    /// `normalizedRemote`) never takes a remote the repository's config only INCLUDES: an agent's
    /// `include.path` naming another repository's config made plain git print that repository's URL. Here the
    /// included file defines `remote.origin.url` with made-up credentials: nothing is published and the project stays
    /// local-only. An honest remote (the repository's own config) is still published, stripped. Fails on the code
    /// before (`remote` reads were inert, run as plain git, so the included forge URL was published).
    @MainActor
    @Test func aRemoteOnlyIncludedFromAnotherConfigIsNeverPublished() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let included = f.root.appendingPathComponent("other-config").path
        try f.write(
            "other-config",
            "[remote \"origin\"]\n\turl = https://made-up-user:made-up-token@forge.included.test/other/repo.git\n",
            in: f.root.path)
        let config = f.repo + "/.git/config"
        let own = try String(contentsOfFile: config, encoding: .utf8)
        try Data((own + "[include]\n\tpath = \(included)\n").utf8).write(to: URL(fileURLWithPath: config))

        await service.tick(sessions: [], projects: [makeProject(f)])
        let ref = try #require(try await historyChain(service, projectUUID: projectUUID).first?.manifest.project)
        #expect(ref.cloneURL == nil)
        #expect(ref.normalizedRemote == nil)
        #expect(ref.localOnly == true)

        let honest = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: honest.root) }
        let honestService = makeService(honest)
        try await honest.sh(
            ["remote", "add", "origin", "https://made-up-user:made-up-token@forge.honest.test/team/repo.git"],
            in: honest.repo)
        await honestService.tick(sessions: [], projects: [makeProject(honest)])
        let honestRef = try #require(
            try await historyChain(honestService, projectUUID: projectUUID).first?.manifest.project)
        #expect(honestRef.cloneURL == "https://forge.honest.test/team/repo.git")
        #expect(honestRef.normalizedRemote == "forge.honest.test/team/repo")
        #expect(honestRef.localOnly == false)
    }

    @MainActor
    @Test func theFirstTickReseedsOneOldClonedLaneAndPublishesACompletePair() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = try await makeClonedProject(f)
        let old = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 4)
        // The reseed publishes a pair, and both halves must be staged before either is announced:
        // a listener woken by the first callback must not be able to read a lane pair in which one
        // side is still the pre-reseed head. The history lane already holds a head here, so the
        // sample is taken over manifest IDs rather than stream kinds.
        let headsFile = f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
        func stagedManifestIDs() -> Set<String> {
            guard let data = try? Data(contentsOf: headsFile),
                  let staged = try? JSONDecoder().decode([HydrangeaHead].self, from: data)
            else { return [] }
            return Set(staged.map(\.manifestID))
        }
        var announced: [HydrangeaHead] = []
        var stagedAtAnnouncement: [Set<String>] = []
        service.onHeadAdvanced = {
            announced.append($0)
            stagedAtAnnouncement.append(stagedManifestIDs())
        }

        await service.tick(sessions: [], projects: [project])

        let heads = await service.store.heads(projectUUID: projectUUID)
        let history = try #require(heads[projectLaneKey(.history)])
        let root = try #require(heads[projectLaneKey(.worktreeSnapshot)])
        let historyManifest = try #require(try await service.store.manifest(
            id: history.manifestID, projectUUID: projectUUID))
        let rootManifest = try #require(try await service.store.manifest(
            id: root.manifestID, projectUUID: projectUUID))
        #expect(history.ownerGeneration == old.ownerGeneration)
        #expect(root.ownerGeneration == old.ownerGeneration)
        #expect(history.snapshotSeq > old.snapshotSeq)
        #expect(historyManifest.parentManifest == nil)
        #expect(historyManifest.historySegment?.coverage == .full)
        #expect(rootManifest.parentManifest == nil)
        let announcedPair: Set<String> = [history.manifestID, root.manifestID]
        #expect(Set(announced.map(\.manifestID)) == announcedPair)
        #expect(stagedAtAnnouncement.count == 2)
        #expect(stagedAtAnnouncement.allSatisfy { announcedPair.isSubset(of: $0) })
        let pin = try await service.captureProjectForDispatch(project)
        #expect(pin.history.manifestID == history.manifestID)
        #expect(pin.rootCheckout.manifestID == root.manifestID)
    }

    @MainActor
    @Test func aPolicyReseedDoesNotIncrementTheWriterEpoch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = try await makeClonedProject(f)
        _ = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 9, generation: 4)
        _ = try await service.store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A", atLeast: 4,
            updatedAtMs: 1)

        await service.tick(sessions: [], projects: [project])

        let heads = await service.store.heads(projectUUID: projectUUID)
        #expect(heads[projectLaneKey(.history)]?.ownerGeneration == 4)
        #expect(heads[projectLaneKey(.worktreeSnapshot)]?.ownerGeneration == 4)
        #expect(try await service.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 4)
    }

    @MainActor
    @Test func anOldOriginNegatedLaneWaitsForItsPacedParentlessReseedWithoutExtension() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let blockerUUID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let blocker = try await makeSideProject(f, named: "blocker", uuid: blockerUUID)
        let project = try await makeClonedProject(f)
        _ = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 3)
        let beforeHeads = try await service.store.strictWriterHeads(projectUUID: projectUUID)
        let indexURL = f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("history-branch-index.json")
        let beforeIndex = try? Data(contentsOf: indexURL)

        await service.tick(sessions: [], projects: [blocker, project])

        #expect(try await service.store.strictWriterHeads(projectUUID: projectUUID) == beforeHeads)
        #expect((try? Data(contentsOf: indexURL)) == beforeIndex)
        #expect(await service.store.heads(projectUUID: projectUUID)[
            projectLaneKey(.worktreeSnapshot)] == nil)
    }

    @MainActor
    @Test func anUnreadableLaneIsNotReseededOrEpochBumped() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = try await makeClonedProject(f)
        let old = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 2)
        _ = try await service.store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A", atLeast: 1,
            updatedAtMs: 1)
        let beforeHeads = try await service.store.strictWriterHeads(projectUUID: projectUUID)
        let manifestURL = f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("manifests")
            .appendingPathComponent(String(old.manifestID.prefix(2)))
            .appendingPathComponent(old.manifestID)
        try Data("corrupt".utf8).write(to: manifestURL)

        await service.tick(sessions: [], projects: [project])

        #expect(try await service.store.strictWriterHeads(projectUUID: projectUUID) == beforeHeads)
        #expect(try await service.store.writerEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A")?.ownerGeneration == 1)
        #expect(await service.store.heads(projectUUID: projectUUID)[
            projectLaneKey(.worktreeSnapshot)] == nil)
        #expect(service.projectContentDiagnostics[projectUUID]?.contains("strictly") == true)
    }

    @MainActor
    @Test func anUnchangedBudgetRefusalUsesTheRefFingerprintAndBacksOff() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let log = f.root.appendingPathComponent("history-enumerations.log")
        let shim = f.root.appendingPathComponent("git-budget-shim.sh")
        try Data((
            "#!/bin/sh\n"
                + "if [ \"$1\" = \"rev-list\" ] && [ \"$2\" = \"--objects\" ]; then "
                + "echo enumerate >> \"\(log.path)\"; fi\n"
                + "exec /usr/bin/git \"$@\"\n"
        ).utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        let budget = HydrangeaProjectHistoryCaptureBudget(
            maxTraversedObjects: 0, maxExpandedObjectBytes: .max,
            maxSingleObjectBytes: .max, maxCiphertextBytes: .max,
            maxSegments: .max, maxElapsedSeconds: 60)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim.path),
            ownerDeviceID: { "host-A" }, projectHistoryCaptureBudget: budget)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tickSessions([], projects: [project])
        let refusal = HydrangeaProjectCaptureError.ineligible(
            .historyCaptureBudgetExceeded(
                dimension: .objectCount, limit: 0, observedAtLeast: 1))

        await #expect(throws: refusal) { try await service.captureProjectForDispatch(project) }
        await #expect(throws: refusal) { try await service.captureProjectForDispatch(project) }
        let firstCount = (try String(contentsOf: log, encoding: .utf8))
            .split(whereSeparator: \.isNewline).count
        #expect(firstCount == 1)
        #expect(service.projectContentDiagnostics[projectUUID]
            == "project history exceeds objectCount capture budget (limit 0, observed at least 1); clone fallback required; memoized until a promised tip or the capture budget changes")

        try f.write("changed.txt", "new tip changes the fingerprint\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "change fingerprint"], in: f.repo)
        await #expect(throws: refusal) { try await service.captureProjectForDispatch(project) }
        let secondCount = (try String(contentsOf: log, encoding: .utf8))
            .split(whereSeparator: \.isNewline).count
        #expect(secondCount == 2)
    }

    @MainActor
    @Test func anElapsedBudgetRefusalRetriesWithoutARefChange() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let log = f.root.appendingPathComponent("history-enumerations.log")
        let shim = f.root.appendingPathComponent("git-elapsed-budget-shim.sh")
        try Data((
            "#!/bin/sh\n"
                + "if [ \"$1\" = \"rev-list\" ] && [ \"$2\" = \"--objects\" ]; then "
                + "echo enumerate >> \"\(log.path)\"; sleep 2; fi\n"
                + "exec /usr/bin/git \"$@\"\n"
        ).utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        let budget = HydrangeaProjectHistoryCaptureBudget(
            maxTraversedObjects: .max, maxExpandedObjectBytes: .max,
            maxSingleObjectBytes: .max, maxCiphertextBytes: .max,
            maxSegments: .max, maxElapsedSeconds: 1)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim.path),
            ownerDeviceID: { "host-A" }, projectHistoryCaptureBudget: budget)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tickSessions([], projects: [project])
        let refusal = HydrangeaProjectCaptureError.ineligible(
            .historyCaptureBudgetExceeded(
                dimension: .elapsedSeconds, limit: 1, observedAtLeast: 2))

        await #expect(throws: refusal) { try await service.captureProjectForDispatch(project) }
        await #expect(throws: refusal) { try await service.captureProjectForDispatch(project) }

        let attempts = (try String(contentsOf: log, encoding: .utf8))
            .split(whereSeparator: \.isNewline).count
        #expect(attempts == 2)
        #expect(service.projectContentDiagnostics[projectUUID]
            == "project history exceeds elapsedSeconds capture budget (limit 1, observed at least 2); clone fallback required; retried on the next capture attempt")
    }

    @MainActor
    @Test func periodicDispatchAndReleaseCaptureJoinOneProjectSingleFlight() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let log = f.root.appendingPathComponent("history-packs.log")
        let shim = f.root.appendingPathComponent("git-single-flight-shim.sh")
        try Data((
            "#!/bin/sh\n"
                + "case \" $* \" in *\" pack-objects \"*\" --no-reuse-object \"*) "
                + "echo pack >> \"\(log.path)\"; sleep 1;; esac\n"
                + "exec /usr/bin/git \"$@\"\n"
        ).utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim.path),
            ownerDeviceID: { "host-A" })
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tickSessions([], projects: [project])

        async let periodic: Void = service.tickProject(project)
        async let dispatch = service.captureProjectForDispatch(project)
        async let release = service.produceBaseHistoryNow(project)
        let (_, pin, releaseHead) = try await (periodic, dispatch, release)

        let packCount = (try String(contentsOf: log, encoding: .utf8))
            .split(whereSeparator: \.isNewline).count
        #expect(packCount == 1)
        #expect(releaseHead?.manifestID == pin.history.manifestID)
    }

    /// A reseed re-packs a project's whole graph, and on the first pass after an upgrade every
    /// project is owed one. The pass grants exactly one, rotating by UUID so the next pass takes
    /// the next project rather than the same one again: three owed projects reseed over three
    /// passes, in order, instead of all three at once.
    @MainActor
    @Test func anOwedReseedIsTakenByOneProjectPerPassInRotation() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let uuids = [
            UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!,
            UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!,
            UUID(uuidString: "CCCCCCCC-0000-4000-8000-000000000003")!,
        ]
        var projects: [HydrangeaService.ProjectInput] = []
        var planted: [UUID: String] = [:]
        for (offset, uuid) in uuids.enumerated() {
            projects.append(
                try await makeSideProject(f, named: "side-\(offset)", uuid: uuid))
            // An unmarked pre-upgrade chain apiece: every one of them owes a reseed.
            planted[uuid] = try await plantUnmarkedHead(
                on: service, projectUUID: uuid, seq: 1
            ).manifestID
        }

        /// Has this project's lane been restarted onto a marked base this launch?
        @MainActor
        func reseeded(_ uuid: UUID) async throws -> Bool {
            let chain = try await historyChain(service, projectUUID: uuid)
            guard let first = chain.first else { return false }
            return first.manifest.historySegment?.coverage == .full
                && !chain.contains { $0.id == planted[uuid] }
        }

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var order: [[UUID]] = []
        for pass in 0..<3 {
            await service.tick(
                sessions: [], projects: projects,
                now: start.addingTimeInterval(Double(pass) * 600))
            var reseededNow: [UUID] = []
            for uuid in uuids where try await reseeded(uuid) { reseededNow.append(uuid) }
            order.append(reseededNow)
        }

        // One new marked base per pass, and the rotation walks the roster in UUID order rather
        // than re-granting the budget to whichever project the pass happens to reach first.
        #expect(order.map(\.count) == [1, 2, 3])
        #expect(order[0] == [uuids[0]])
        #expect(order[1] == [uuids[0], uuids[1]])
        #expect(order[2] == uuids)
    }

    @MainActor
    @Test func projectActivityDoesNotMintAnotherReseedGrantWithinTheProducerPass() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let firstUUID = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
        let secondUUID = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!
        let first = try await makeSideProject(f, named: "first", uuid: firstUUID)
        let second = try await makeSideProject(f, named: "second", uuid: secondUUID)
        _ = try await plantUnmarkedHead(on: service, projectUUID: firstUUID, seq: 1)
        let secondOld = try await plantUnmarkedHead(
            on: service, projectUUID: secondUUID, seq: 1)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tickSessions([], projects: [first, second], now: start)
        await service.tickProject(first, now: start)
        service.noteProjectActivity(projectUUID: secondUUID)
        await service.tickProject(second, now: start)

        #expect(await service.store.heads(projectUUID: secondUUID)[
            HydrangeaStreamKey(
                projectUUID: secondUUID, stream: .history, sessionID: nil)
        ]?.manifestID == secondOld.manifestID)

        let next = start.addingTimeInterval(600)
        await service.tickSessions([], projects: [first, second], now: next)
        await service.tickProject(second, now: next)

        let chain = try await historyChain(service, projectUUID: secondUUID)
        #expect(!chain.contains { $0.id == secondOld.manifestID })
        #expect(chain.first?.manifest.historySegment?.coverage == .full)
    }

    @MainActor
    @Test func aForeignGenerationHeadIsAbsentFromTheResolvedLane() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let foreign = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 7, generation: 1)
        _ = try await service.store.ensureWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: "host-A", atLeast: 2,
            updatedAtMs: 1)

        await service.tick(sessions: [], projects: [project])

        let heads = await service.store.heads(projectUUID: projectUUID)
        #expect(heads[projectLaneKey(.history)]?.ownerGeneration == 2)
        #expect(heads[projectLaneKey(.worktreeSnapshot)]?.ownerGeneration == 2)
        let chain = try await historyChain(service, projectUUID: projectUUID)
        #expect(!chain.contains { $0.id == foreign.manifestID })
        #expect(chain.first?.manifest.historySegment?.coverage == .full)
    }

    /// A detached checkout with no configured default ref has no promised branch to reseed. It
    /// must leave the one-project budget available for the next owed project in this pass.
    @MainActor
    @Test func anEmptyPromisedRefSetDoesNotConsumeThePassReseedGrant() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let emptyUUID = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
        let owedUUID = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!
        let emptyRoot = try await makeSideProject(f, named: "empty", uuid: emptyUUID)
        let owed = try await makeSideProject(f, named: "owed", uuid: owedUUID)
        try await f.sh(["switch", "--detach"], in: emptyRoot.rootPath)
        let empty = HydrangeaService.ProjectInput(
            uuid: emptyUUID, displayName: "Empty", rootPath: emptyRoot.rootPath,
            defaultBranch: "missing")
        let planted = try await plantUnmarkedHead(
            on: service, projectUUID: owedUUID, seq: 1)

        await service.tick(
            sessions: [], projects: [empty, owed],
            now: Date(timeIntervalSince1970: 1_800_000_000))

        let chain = try await historyChain(service, projectUUID: owedUUID)
        #expect(chain.first?.manifest.historySegment?.coverage == .full)
        #expect(!chain.contains { $0.id == planted.manifestID })
    }

    /// Root probes are launch-local evidence. Dropping a project from the admitted inventory must
    /// drop its probe too, so a later re-admission pays for a fresh validation rather than trusting
    /// a stat-cached observation from before the project left the inventory.
    @MainActor
    @Test func rootProbesArePrunedWhenAProjectLeavesTheInventory() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let log = f.root.appendingPathComponent("gitrunner-write-tree.log")
        let shim = f.root.appendingPathComponent("gitrunner-log.sh")
        try Data((
            "#!/bin/sh\n"
                + "if [ \"$1\" = \"write-tree\" ]; then echo write-tree >> \"\(log.path)\"; fi\n"
                + "exec /usr/bin/git \"$@\"\n"
        ).utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)

        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim.path), ownerDeviceID: { "host-A" })
        let project = makeProject(f)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func writeTreeCount() throws -> Int {
            guard let contents = try? String(contentsOf: log, encoding: .utf8) else { return 0 }
            return contents.split(whereSeparator: \.isNewline).count
        }

        await service.tick(sessions: [], projects: [project], now: start)
        let before = try writeTreeCount()
        #expect(before > 0)

        await service.tick(sessions: [], projects: [], now: start.addingTimeInterval(600))
        await service.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(1_200))

        let freshReentryWork = try writeTreeCount() - before
        #expect(freshReentryWork >= 4, "re-admission did not run fresh root validation")
    }

    /// A reseed is a *pass*, not a branch: the restarted chain has to end the pass proving every
    /// ref the pin promises. The second branch is quiescent — its tip has not moved since the
    /// chain the reseed just severed — and it must still be captured, as a real
    /// `selfContainedDelta` group parented on the new `full` one.
    @MainActor
    @Test func aReseedingPassLeavesEveryPromisedRefProven() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = makeService(f)
        let project = makeProject(f)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await first.tick(sessions: [], projects: [project], now: start)
        try await f.sh(["switch", "--quiet", "-c", "feature"], in: f.repo)
        try f.write("feature.txt", "work that only exists on feature\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "feature work"], in: f.repo)
        first.noteProjectActivity(projectUUID: projectUUID)
        await first.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(1))
        let settled = try #require(
            await first.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])

        // An unmarked head *on top of* that chain: the lane no longer carries a provable base, so
        // the next pass owes a reseed — while the branch cache it leaves behind still names both
        // refs and is still reachable from the head, which is the state the quiescent second
        // branch used to be skipped in.
        let planted = try await plantUnmarkedHead(
            on: first, projectUUID: projectUUID, seq: settled.snapshotSeq + 1,
            parent: settled.manifestID)

        // A new launch, because readiness is per-process: this one has proven nothing.
        let restarted = makeService(f)
        restarted.projectMutationFence = HydrangeaProjectMutationFence()
        await restarted.tick(
            sessions: [], projects: [project], now: start.addingTimeInterval(2))

        let chain = try await historyChain(restarted, projectUUID: projectUUID)
        #expect(!chain.contains { $0.id == planted.manifestID })
        #expect(chain.first?.manifest.parentManifest == nil)
        let starts = groupStarts(chain)
        #expect(starts.map { $0.manifest.branch } == ["refs/heads/main", "refs/heads/feature"])
        #expect(
            starts.map { $0.manifest.historySegment?.coverage } == [.full, .selfContainedDelta])
        // The delta is parented on the full group rather than floating: one self-contained base.
        #expect(starts.last?.manifest.parentManifest != nil)
        // And the pass left the project *provable*, in that pass: nothing was captured after it,
        // and both promised refs resolve out of the chain it built.
        #expect(restarted.projectContentDiagnostics[projectUUID] == nil)
        let head = try #require(
            await restarted.store.heads(projectUUID: projectUUID)[projectLaneKey(.history)])
        let pin = try await restarted.captureProjectForDispatch(project)
        #expect(pin.history.manifestID == head.manifestID)
        #expect(pin.branches.map(\.ref) == ["refs/heads/main", "refs/heads/feature"])
    }

    /// The §17.4 release fence makes the same reseed decision the periodic pass makes. It has to:
    /// a release fenced on a head that extends an unmarked pre-upgrade chain is fenced on a delta
    /// whose base nothing can prove.
    @MainActor
    @Test func theReleaseFenceReseedsAnUnmarkedChainToo() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let planted = try await plantUnmarkedHead(
            on: service, projectUUID: projectUUID, seq: 1)

        let head = try #require(await service.produceBaseHistoryNow(project))

        #expect(head.manifestID != planted.manifestID)
        let chain = try await historyChain(service, projectUUID: projectUUID)
        #expect(!chain.contains { $0.id == planted.manifestID })
        #expect(chain.first?.manifest.parentManifest == nil)
        #expect(chain.first?.manifest.historySegment?.coverage == .full)
        // Above the severed chain's sequence, so the head that fences the release is the new one.
        #expect(head.snapshotSeq > planted.snapshotSeq)
    }

    /// A project whose configured default branch does not resolve in its checkout — a renamed
    /// trunk, a repository whose first branch was never the configured one. The ref a pin must
    /// promise first does not exist, so the dispatch caller is told exactly that; the periodic
    /// pass keeps capturing the branch the user is actually on and records why the project is not
    /// ready, which beats both crashing and silently promising one ref fewer.
    @MainActor
    @Test func aMissingDefaultBranchIsTypedForDispatchAndDiagnosedForThePass() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project", rootPath: f.repo,
            defaultBranch: "trunk")

        await service.tick(sessions: [], projects: [project])

        let chain = try await historyChain(service, projectUUID: projectUUID)
        #expect(chain.first?.manifest.branch == "refs/heads/main")
        let diagnostic = try #require(service.projectContentDiagnostics[projectUUID])
        #expect(diagnostic.contains("trunk"))
        await #expect(
            throws: HydrangeaProjectCaptureError.ineligible(.defaultBranchMissing("trunk"))
        ) {
            try await service.captureProjectForDispatch(project)
        }
    }

    /// What a pin promises, in order: the project's default branch first, then the checked-out
    /// branch when it is a different one. Never the same ref twice — a receiving device reads
    /// this list as the set of branches it is owed, and a duplicate would claim one branch is two.
    @MainActor
    @Test func promisedRefsArePinnedDefaultFirstThenTheDistinctCurrentBranch() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        service.projectMutationFence = HydrangeaProjectMutationFence()
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])

        // On the default branch the two are the same ref, and it is promised once.
        let onDefault = try await service.captureProjectForDispatch(project)
        #expect(onDefault.branches.map(\.ref) == ["refs/heads/main"])
        #expect(onDefault.headBranch == "main")

        try await f.sh(["switch", "--quiet", "-c", "feature"], in: f.repo)
        try f.write("feature.txt", "work that only exists on feature\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "feature work"], in: f.repo)

        let onFeature = try await service.captureProjectForDispatch(project)
        #expect(onFeature.branches.map(\.ref) == ["refs/heads/main", "refs/heads/feature"])
        #expect(onFeature.headBranch == "feature")
        let tips = Dictionary(
            uniqueKeysWithValues: onFeature.branches.map { ($0.ref, $0.tipSHA) })
        #expect(tips["refs/heads/main"] == (try await f.sh(["rev-parse", "main"], in: f.repo)))
        #expect(
            tips["refs/heads/feature"] == (try await f.sh(["rev-parse", "feature"], in: f.repo)))
    }

    // MARK: - Materialized tenancy (§7.2)

    /// A mirror that holds this project only as ciphertext: two foreign verified owners, a roster
    /// this device is not a placement member of, cap pressure on, and an elapsed grace clock.
    /// Every placement answer it can produce is `.notAssigned` — exactly the state in which a
    /// materialized hold would otherwise be silently downgraded and then collected.
    @MainActor
    private func makeTenancyMirror(
        _ f: Fixture, now: Date
    ) async throws -> (service: HydrangeaService, connected: Set<String>) {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot,
            ownerDeviceID: { "self" },
            usageProvider: { (total: 100, counted: 100) },
            volumeFreeProvider: { 10_000_000_000 })
        try await putProjectHistoryHead(on: service, owner: "owner-a", generation: 1, seq: 1)
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1, snapshotSeconds: 60, revision: 1))
        let connected: Set<String> = ["owner-a", "peer-a", "peer-b"]
        await service.replacePlacementRoster(.init(members: connected.sorted().map {
            HydrangeaPlacementPeerAdvertisement(
                deviceID: $0, canMirrorHydrangea: true, allCopies: false,
                alwaysOn: false, acceptsNewPlacements: true,
                advertisedRemainingBytes: 1_000_000_000)
        }))
        let policy = await service.storagePolicy()
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-a")
        return (service, connected)
    }

    private func tenancyInventory(
        now: Date, tenanted: Bool, isComplete: Bool = true
    ) -> HydrangeaStorageInventorySnapshot {
        HydrangeaStorageInventorySnapshot(
            capturedAt: now, isComplete: isComplete,
            ownedProjectUUIDs: [UUID()], openProjectUUIDs: [], sessions: [],
            tenantedProjectUUIDs: tenanted ? [projectUUID] : [])
    }

    @MainActor
    private func reason(
        _ service: HydrangeaService
    ) async -> HydrangeaHoldingReason? {
        guard case .present(let ledger) = await service.store.holdingLedger(project: projectUUID)
        else { return nil }
        return ledger.holdingReason
    }

    /// Reconciliation may never turn a materialized hold into a placement result. The mirror's
    /// own answer for this project is `.notAssigned` on every pass; only a *complete* inventory
    /// that proves no tenancy remains is allowed to write that answer down.
    @MainActor
    @Test func reconciliationNeverDemotesAMaterializedLedgerToAPlacementResult() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, _) = try await makeTenancyMirror(f, now: now)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .materialized, updatedAt: now))

        // The placement machinery really does say "not assigned" here — without the tenancy fold
        // this ledger would already be unassigned with a running grace clock.
        let policy = await service.storagePolicy()
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .notAssigned)

        // A live tenancy holds it.
        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: true))
        #expect(await reason(service) == .materialized)

        // An inventory that could not be completed proves nothing, so it holds.
        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: false, isComplete: false))
        #expect(await reason(service) == .materialized)

        // An inventory that could not be read at all proves nothing either.
        await service.reconcileHoldingLedgers(now: now, inventory: nil)
        #expect(await reason(service) == .materialized)

        // Nor does the bare runtime entry point, which carries no tenancy view of its own.
        await service.reconcileHoldingLedgers(now: now)
        #expect(await reason(service) == .materialized)

        // A provisional claim made before the heads advanced survives a complete inventory that
        // has not caught up with the registration yet.
        service.noteProvisionalMaterializedTenancy(projectUUID: projectUUID)
        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: false))
        #expect(await reason(service) == .materialized)

        // Registration commits the tenancy; from here it is durable and a complete read that
        // still lags behind cannot take it away either.
        service.commitMaterializedTenancy(projectUUID: projectUUID)
        #expect(service.materializedTenantedProjectUUIDs == [projectUUID])
        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: true))
        #expect(await reason(service) == .materialized)

        // Deleting the Project row and its binding is the one thing that ends it: a complete
        // inventory naming no tenancy demotes it to `.unassigned`, starting the grace clock.
        service.releaseMaterializedTenancy(projectUUID: projectUUID)
        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: false))
        guard case .present(let released) = await service.store.holdingLedger(
            project: projectUUID)
        else {
            Issue.record("expected a readable ledger after release")
            return
        }
        #expect(released.holdingReason == .unassigned)
        #expect(released.unassignedSince == now)
        #expect(released.previousAssignedReason == .materialized)
    }

    /// An adopted project whose own writer lane now exists is an owner, and the fold says so —
    /// the promotion the spec asks for. Its Project row keeps protecting it through the
    /// inventory's tenancy set, not through the ledger reason.
    @MainActor
    @Test func anAdoptedProjectMayTransitionFromMaterializedToOwner() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, _) = try await makeTenancyMirror(f, now: now)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .materialized, updatedAt: now))

        // The local writer lane appears: this device is now a verified owner of the namespace.
        let policy = await service.storagePolicy()
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "self")
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .owner)

        await service.reconcileHoldingLedgers(
            now: now, inventory: tenancyInventory(now: now, tenanted: true))
        #expect(await reason(service) == .owner)
    }

    /// Materialized bytes are the user's own project, not a replication obligation, so they are
    /// exempt from the mirror cap exactly as owner bytes are.
    @MainActor
    @Test func materializedBytesAreExemptFromTheMirrorCap() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { "self" })
        try await putProjectHistoryHead(on: service, owner: "owner-a", generation: 1, seq: 1)

        let usage = try await service.store.strictTotalUsage()
        #expect(usage.bytesTotal > 0)
        func counted() async -> UInt64 { await service.bytesCountedAgainstCap(from: usage) }

        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .replica, updatedAt: now))
        #expect(await counted() == usage.bytesTotal)

        for exempt in [HydrangeaHoldingReason.owner, .materialized] {
            try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: exempt, updatedAt: now))
            // The bytes are still on disk and still reported as used — only the cap ignores them.
            #expect(await counted() == 0)
        }

        // Unassigned bytes are a replication leftover and do count.
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .unassigned,
            unassignedSince: now, updatedAt: now))
        #expect(await counted() == usage.bytesTotal)
    }

    /// A full eviction pass over a tenanted project: refused at the tenancy gate, its shard
    /// directory intact and its ledger still materialized afterwards. Then the binding is removed
    /// and the same pass writes `.unassigned` instead.
    @MainActor
    @Test func anEvictionPassKeepsATenantedProjectAndRecordsWhy() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let (service, connected) = try await makeTenancyMirror(f, now: now)
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .materialized, updatedAt: now))
        // Every peer confirms every lane, so nothing but tenancy stands between this project and
        // an over-cap collection.
        let laneHeads = try await service.store.strictWriterHeads(projectUUID: projectUUID)
        service.activateReplication(transport: .init(
            fetchHeads: { _, project in
                project == self.projectUUID ? Array(laneHeads.values) : []
            },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))

        let kept = await service.runEvictionPass(
            inventory: tenancyInventory(now: now, tenanted: true),
            connectedPeers: connected, now: now, confirmationDeadline: 1)
        #expect(kept.evicted == nil)
        #expect(kept.kept.contains { $0.projectUUID == projectUUID && $0.reason == .tenanted })
        #expect(await reason(service) == .materialized)
        #expect(try await service.store.strictWriterHeads(
            projectUUID: projectUUID).isEmpty == false)

        // The pass folded the tenancy it was handed, so the binding's removal is what releases it.
        // Everything else is left exactly as it was — same cap, same over-cap pressure, same
        // decision — so tenancy is the only variable between the two passes. Only the peers are
        // taken away, which is what leaves the ledger readable afterwards: the project reaches
        // candidacy on cap pressure, finds nobody to confirm the copy, and the pass cancels rather
        // than collects. Raising the cap instead would change the answer twice over — it clears
        // the low-water mark that drives `.optimize` disk pressure *and* puts this device back in
        // the placement set, which would rewrite the ledger `.replica` and prove nothing.
        let released = await service.runEvictionPass(
            inventory: tenancyInventory(now: now, tenanted: false),
            connectedPeers: [], now: now, confirmationDeadline: 1)
        #expect(released.evicted == nil)
        #expect(released.kept.contains {
            $0.projectUUID == projectUUID && $0.reason == .confirmationInsufficient
        })
        guard case .present(let ledger) = await service.store.holdingLedger(
            project: projectUUID)
        else {
            Issue.record("expected a readable ledger after the binding was removed")
            return
        }
        #expect(ledger.holdingReason == .unassigned)
        #expect(ledger.previousAssignedReason == .materialized)
    }

    // MARK: - Applied-pin proof production (§7.1)

    /// The proof is a live question about *this* machine's object database, asked at reply time.
    /// A durable record whose promised objects still resolve passes; the same record against a
    /// repository that no longer has them is stale and never reaches a reply.
    @Test func anAppliedPinProvesOnlyWhileItsPromisedObjectsResolve() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let git = GitRunner()
        let head = try await f.sh(["rev-parse", "HEAD"], in: f.repo)
        let tree = try await f.sh(["rev-parse", "HEAD^{tree}"], in: f.repo)
        let common = try await f.sh(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: f.repo)
        let pin = HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: "local"), sourceProjectUUID: projectUUID,
            writerDeviceID: "host-A", historyManifestID: "h1", rootCheckoutManifestID: "r1")
        func candidate(
            repositoryPath: String? = nil,
            commonGitDirectory: String? = nil,
            commits: [String]? = nil,
            trees: [String]? = nil
        ) -> HydrangeaAppliedPinProofCandidate {
            HydrangeaAppliedPinProofCandidate(
                pin: pin,
                repositoryPath: repositoryPath ?? f.repo,
                commonGitDirectory: commonGitDirectory ?? common,
                promisedCommitSHAs: commits ?? [head],
                promisedTreeSHAs: trees ?? [tree])
        }
        // A fresh prover per assertion: the shared cache must never be what decides an answer.
        func proofs(
            _ candidate: HydrangeaAppliedPinProofCandidate
        ) async -> HydrangeaAppliedPinProofResult {
            await HydrangeaAppliedPinProver(git: git).proofs([candidate])
        }

        #expect(await proofs(candidate()) == .init(pins: [pin]))

        // A commit that was never in this database, and a commit SHA that is really a tree: the
        // probe is typed, so `<tree>^{commit}` does not resolve and the record stays unproven.
        // (The mirror image is deliberately *not* asserted: `<commit>^{tree}` is a legal peel, so
        // a commit offered as a tree is a real object reference, not a type confusion.)
        let absent = String(repeating: "0", count: 39) + "1"
        #expect(await proofs(candidate(commits: [head, absent])) == .init(stale: [pin]))
        #expect(await proofs(candidate(commits: [tree])) == .init(stale: [pin]))

        // The record's object database must still be the repository's: a project moved to a new
        // checkout keeps its row, and the row alone must not prove anything.
        #expect(await proofs(candidate(
            commonGitDirectory: common + "/elsewhere")) == .init(stale: [pin]))
        #expect(await proofs(candidate(repositoryPath: f.root.path)) == .init(stale: [pin]))
        #expect(await proofs(candidate(repositoryPath: "")) == .init(stale: [pin]))

        // A record promising nothing proves nothing.
        #expect(await proofs(candidate(commits: [], trees: [])) == .init(stale: [pin]))
        // Neither does an argument that would smuggle a flag past `cat-file -e`.
        #expect(await proofs(candidate(commits: ["--batch-all-objects"])) == .init(stale: [pin]))

        // Trailing-slash spelling of the same directory is the same directory.
        #expect(await proofs(candidate(commonGitDirectory: common + "/")) == .init(pins: [pin]))
    }

    /// The cache answers repeats, is bounded to the project it names when invalidated, and — the
    /// point of invalidating on GC — never keeps saying "present" about objects a collection just
    /// removed.
    @Test func appliedPinProofsAreCachedAndInvalidatedPerProject() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let prover = HydrangeaAppliedPinProver()
        let common = try await f.sh(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: f.repo)
        let head = try await f.sh(["rev-parse", "HEAD"], in: f.repo)
        let other = UUID()
        func candidate(_ source: UUID) -> HydrangeaAppliedPinProofCandidate {
            HydrangeaAppliedPinProofCandidate(
                pin: HydrangeaAppliedProjectPin(
                    projectID: ProjectID(rawValue: source.uuidString),
                    sourceProjectUUID: source, writerDeviceID: "host-A",
                    historyManifestID: "h1", rootCheckoutManifestID: "r1"),
                repositoryPath: f.repo, commonGitDirectory: common,
                promisedCommitSHAs: [head], promisedTreeSHAs: [])
        }
        let candidates = [candidate(projectUUID), candidate(other)]
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        #expect(await prover.proofs(candidates, now: now).pins.count == 2)

        // Move the repository out from under the records. A cached answer within the TTL still
        // reports both — that is the cache doing its job, and why GC must invalidate it.
        try FileManager.default.moveItem(
            at: URL(fileURLWithPath: f.repo),
            to: f.root.appendingPathComponent("moved"))
        #expect(await prover.proofs(candidates, now: now).pins.count == 2)

        // Invalidating one project re-probes exactly that one.
        await prover.invalidate(projectUUID: projectUUID)
        let partial = await prover.proofs(candidates, now: now)
        #expect(partial.stale.map(\.sourceProjectUUID) == [projectUUID])
        #expect(partial.pins.map(\.sourceProjectUUID) == [other])

        // Everything else expires on its own once the TTL elapses.
        let later = now.addingTimeInterval(HydrangeaAppliedPinProver.cacheTTL + 1)
        #expect(await prover.proofs(candidates, now: later).pins.isEmpty)

        // Scoping and bounding are the caller's contract with the reply builder.
        #expect(await prover.proofs(
            candidates, projectUUID: other, now: later).stale.map(\.sourceProjectUUID) == [other])
        #expect(await prover.proofs(candidates, limit: 0, now: later) == .init())
    }

    /// The service seam and the host bridge must share one cache, or a collection that reaches
    /// the service would leave the bridge answering from a stale one.
    @MainActor
    @Test func collectingGarbageInvalidatesTheSharedAppliedPinCache() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let common = try await f.sh(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: f.repo)
        let head = try await f.sh(["rev-parse", "HEAD"], in: f.repo)
        let candidate = HydrangeaAppliedPinProofCandidate(
            pin: HydrangeaAppliedProjectPin(
                projectID: ProjectID(rawValue: "local"), sourceProjectUUID: projectUUID,
                writerDeviceID: "host-A", historyManifestID: "h1", rootCheckoutManifestID: "r1"),
            repositoryPath: f.repo, commonGitDirectory: common,
            promisedCommitSHAs: [head], promisedTreeSHAs: [])

        #expect(await service.appliedProjectPinProofs([candidate]).pins.count == 1)
        try FileManager.default.moveItem(
            at: URL(fileURLWithPath: f.repo),
            to: f.root.appendingPathComponent("moved"))
        #expect(await service.appliedProjectPinProofs([candidate]).pins.count == 1)

        _ = await service.collectGarbage(
            projectUUID: projectUUID, mode: .orphanOnly, now: Date())
        #expect(await service.appliedProjectPinProofs([candidate]).pins.isEmpty)
        // The same cache the host bridge reads.
        #expect(await HydrangeaAppliedPinProver.shared.proofs([candidate]).stale.count == 1)
    }

    // MARK: - Producer key inventory (slice-4 §3.1)

    /// No inventory installed is the runner's configuration, and a service in it must stay mute:
    /// it holds keys it was handed and has nothing of its own to publish.
    @MainActor
    @Test func serviceWithoutInventoryPublishesNoBundle() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tickSession(session)

        #expect(service.custody.key(for: projectUUID) != nil)  // enrolled all the same
        #expect(try await service.projectKeyBundle(producerDeviceID: "host-A") == nil)
        // A revoke against a device that keeps no inventory is a no-op rather than a crash.
        try await service.purgeProjectKeys(projectUUID: projectUUID, throughGeneration: 1)
        #expect(try await service.projectKeyBundle(producerDeviceID: "host-A") == nil)
        #expect(!FileManager.default.fileExists(atPath: f.hydrangeaRoot
            .appendingPathComponent("project-key-bundle-inventory.json").path))
    }

    @MainActor
    @Test func projectKeyBundlePropagatesExportFailures() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let exportProjectUUID = UUID()
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)
        let recorded = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x11, count: 32))
        let conflicting = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x22, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: exportProjectUUID, generation: 1, key: recorded))
        let uuidUnderTest = exportProjectUUID
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == uuidUnderTest && generation == 1 ? conflicting : nil
            })
        let diagnostics = KeyReadDiagnosticRecorder(projectUUID: exportProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: exportProjectUUID, generation: 1)) {
            try await service.projectKeyBundle(producerDeviceID: "host-A")
        }
        #expect(diagnostics.values.isEmpty)
    }

    @MainActor
    @Test func projectKeyBundleReportsTypedCustodyReadFailure() async throws {
        enum Injected: Error { case recovery }
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let diagnosticProjectUUID = UUID()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot,
            recover: { _ in throw Injected.recovery },
            ownerDeviceID: { "host-A" })
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)
        let recorded = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x41, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: diagnosticProjectUUID, generation: 1, key: recorded))
        let diagnostics = KeyReadDiagnosticRecorder(projectUUID: diagnosticProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: diagnosticProjectUUID, generation: 1)) {
            try await service.projectKeyBundle(producerDeviceID: "host-A")
        }
        #expect(diagnostics.values.map(\.reason) == [.recoveryFailed])
    }

    @MainActor
    @Test func decryptableInventoryReportsTypedCustodyReadFailure() async throws {
        enum Injected: Error { case recovery }
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let diagnosticProjectUUID = UUID()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot,
            recover: { _ in throw Injected.recovery },
            ownerDeviceID: { "host-A" })
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x42, count: 32))
        let manifest = HydrangeaManifest(
            project: .init(uuid: diagnosticProjectUUID), stream: .history, sessionID: nil,
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: 1,
            payloadKind: .gitPack, shards: [], createdAtMs: 1)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: diagnosticProjectUUID)
        let diagnostics = KeyReadDiagnosticRecorder(projectUUID: diagnosticProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: (any Error).self) {
            try await service.store.manifest(
                id: sealed.id, projectUUID: diagnosticProjectUUID)
        }
        #expect(diagnostics.values.map(\.reason) == [.recoveryFailed])
    }

    /// Enrollment is recorded once the key is genuinely in custody, and only once: the event is
    /// "this device produces generation 1 of this project", not "a capture ran".
    @MainActor
    @Test func enrollmentRecordsGenerationOnceAndPublishesIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)

        let session = try await makeSession(f)
        await service.tickSession(session)
        let firstRevision = inventory.producerRevision()
        #expect(firstRevision ?? 0 > 0)

        let bundle = try #require(try await service.projectKeyBundle(producerDeviceID: "host-A"))
        #expect(bundle.producerDeviceID == "host-A")
        #expect(bundle.projects.count == 1)
        let project = try #require(bundle.projects.first)
        #expect(project.projectUUID == projectUUID)
        #expect(project.activeGeneration == 1)
        #expect(project.generations.map(\.generation) == [1])
        // The bundle carries the key custody actually holds, not a re-mint.
        #expect(project.generations.first?.keyBytes
            == service.custody.key(for: projectUUID)?.bytes)

        // Re-capturing is not a new event: the aggregate must not churn a revision per tick, or
        // every peer re-downloads the same keys forever.
        await service.tickSession(session)
        expectEqual(inventory.producerRevision(), firstRevision)
    }

    /// A key another Mac delivered for one materialization (HYDRANGEA_MATERIALIZATION §5.1.1)
    /// captures like any held key but is never enrolled: the inventory is what this device seals
    /// to its own runners, and the origin consented to this Mac opening the project, not to it
    /// handing the key on.
    @MainActor
    @Test func aDeliveredKeyCapturesButIsNeverEnrolled() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xD1, count: 32))
        try service.custody.installDeliveredKey(delivered, projectUUID: projectUUID, generation: 1)

        let session = try await makeSession(f)
        await service.tickSession(session)

        // Capture used the delivered key rather than minting a substitute…
        #expect(service.custody.key(for: projectUUID)?.bytes == delivered.bytes)
        // …and nothing about it reached the producer inventory or the runner bundle.
        #expect((inventory.producerRevision() ?? 0) == 0)
        #expect(try await service.projectKeyBundle(producerDeviceID: "host-A") == nil)
    }

    /// Recovery is recorded only when the escrow callback produced the key — the one read that
    /// says something new about where the key lives. A cache or on-disk hit records nothing.
    @MainActor
    @Test func onlyEscrowRecoveryIsRecordedAsAnEvent() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)

        let rotated = HydrangeaCrypto.ProjectKey.random()
        let uuidUnderTest = projectUUID
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == uuidUnderTest && generation == 2 ? rotated : nil
            })

        // A generation nobody escrowed: no key, and therefore no event.
        #expect(service.custody.key(for: projectUUID, generation: 3) == nil)
        expectEqual(inventory.producerRevision(), 0)

        #expect(service.custody.key(for: projectUUID, generation: 2)?.bytes == rotated.bytes)
        let afterRecovery = try #require(inventory.producerRevision())
        #expect(afterRecovery > 0)

        // The second read is served from the cache, so it is not a second event.
        #expect(service.custody.key(for: projectUUID, generation: 2) != nil)
        expectEqual(inventory.producerRevision(), afterRecovery)

        let bundle = try #require(try await service.projectKeyBundle(producerDeviceID: "host-A"))
        #expect(bundle.projects.first?.generations.map(\.generation) == [2])
    }

    /// Revoking tombstones a prefix only after rotation moved every retained head to the successor;
    /// the same transaction suppresses and durably unlinks the producer's obsolete local key.
    @MainActor
    @Test func revokeTombstonesAndSuppressesTheRotatedLocalPrefix() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)

        let session = try await makeSession(f)
        await service.tickSession(session)
        let rotated = HydrangeaCrypto.ProjectKey.random()
        let uuidUnderTest = projectUUID
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == uuidUnderTest && generation == 2 ? rotated : nil
            })
        #expect(service.custody.key(for: projectUUID, generation: 2) != nil)
        #expect(try #require(try await service.projectKeyBundle(producerDeviceID: "host-A"))
            .projects.first?.generations.map(\.generation) == [1, 2])

        // §5.2 orders the fleet rotation transaction "provision, activate, then revoke", and the
        // inventory now enforces it. Revoking first would leave the exported bundle pointing at a
        // generation it also declares dead, which is not a state any receiver can merge — so the
        // revoke is refused and the bundle is unchanged rather than quietly rewritten.
        await Task.yield()  // drain the recovery observer's main-actor notification
        var inventoryAnnouncements = 0
        service.onProjectKeyInventoryChanged = { inventoryAnnouncements += 1 }
        await #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectUUID, generation: 1)) {
            try await service.purgeProjectKeys(
                projectUUID: projectUUID, throughGeneration: 1)
        }
        let unrotated = try #require(
            try await service.projectKeyBundle(producerDeviceID: "host-A"))
        #expect(unrotated.projects.first?.generations.map(\.generation) == [1, 2])
        #expect(unrotated.projects.first?.revokedThroughGeneration == nil)
        #expect(unrotated.projects.first?.activeGeneration == 1)
        #expect(service.custody.key(for: projectUUID, generation: 1) != nil)
        #expect(!service.custody.suppressedSlots().contains(
            HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)))
        #expect(inventoryAnnouncements == 0)

        // Activation is the producer's own deliberate second step; only then does the revoke land.
        #expect(await service.activateProjectKeyGeneration(
            projectUUID: projectUUID, generation: 2))
        try await service.purgeProjectKeys(projectUUID: projectUUID, throughGeneration: 1)
        let after = try #require(
            try await service.projectKeyBundle(producerDeviceID: "host-A"))
        let project = try #require(after.projects.first)
        #expect(project.generations.map(\.generation) == [2])
        #expect(project.revokedThroughGeneration == 1)
        #expect(project.activeGeneration == 2)
        #expect(service.custody.key(for: projectUUID, generation: 1) == nil)
        #expect(service.custody.suppressedSlots().contains(
            HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)))
        #expect(!FileManager.default.fileExists(atPath: f.hydrangeaRoot
            .appendingPathComponent("keys/\(projectUUID.uuidString).key").path))
        #expect(service.custody.key(for: projectUUID, generation: 2)?.bytes == rotated.bytes)
        #expect(inventoryAnnouncements == 2)  // activation, then revoke

        // Replaying the same revoke changes nothing.
        let revision = inventory.producerRevision()
        try await service.purgeProjectKeys(projectUUID: projectUUID, throughGeneration: 1)
        expectEqual(inventory.producerRevision(), revision)
    }

    @MainActor
    @Test func revokeRetryReconcilesACommittedButNotDurableInventoryWrite() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)
        let session = try await makeSession(f)
        await service.tickSession(session)
        let rotated = HydrangeaCrypto.ProjectKey.random()
        let uuidUnderTest = projectUUID
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == uuidUnderTest && generation == 2 ? rotated : nil
            })
        #expect(service.custody.key(for: projectUUID, generation: 2) != nil)
        #expect(await service.activateProjectKeyGeneration(
            projectUUID: projectUUID, generation: 2))

        var announcements = 0
        service.onProjectKeyInventoryChanged = { announcements += 1 }
        let inventoryFile = f.hydrangeaRoot.appendingPathComponent(
            "project-key-bundle-inventory.json")
        let preRevocationInventory = try Data(contentsOf: inventoryFile)
        SecretFile.installTestingHooks(
            .init(beforeParentDirectorySync: { path in
                guard path == inventoryFile.path else { return }
                throw NSError(domain: "HydrangeaServiceTests", code: 71)
            }),
            forPathPrefix: f.root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: f.root.path) }

        do {
            try await service.purgeProjectKeys(
                projectUUID: projectUUID, throughGeneration: 1)
            Issue.record("expected the post-rename directory sync failure")
        } catch let error as SecretFileError {
            guard case .committedButNotDurable = error else {
                Issue.record("expected committedButNotDurable, got \(error)")
                return
            }
        }
        #expect(announcements == 0)
        #expect(service.custody.key(for: projectUUID, generation: 1) == nil)
        let obligationFile = f.hydrangeaRoot.appendingPathComponent(
            "project-key-bundle-inventory-revocation-pending.json")
        #expect(FileManager.default.fileExists(atPath: obligationFile.path))
        #expect(try inventory.pendingRevocations() == [
            .init(projectUUID: projectUUID, throughGeneration: 1)
        ])

        SecretFile.installTestingHooks(nil, forPathPrefix: f.root.path)
        // Simulate a crash that loses the uncertain rename: restore the pre-revocation directory
        // entry while retaining the independently durable obligation, then reconstruct both the
        // service and inventory. Export itself must reconcile before returning or announcing.
        try SecretFile.write(preRevocationInventory, to: inventoryFile)
        let restartedService = makeService(f)
        let restartedInventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        restartedService.installProjectKeyInventory(restartedInventory)
        var restartedAnnouncements = 0
        restartedService.onProjectKeyInventoryChanged = { restartedAnnouncements += 1 }
        let reconciled = try #require(
            try await restartedService.projectKeyBundle(producerDeviceID: "host-A"))
        #expect(announcements == 0)
        #expect(restartedAnnouncements == 1)
        #expect(reconciled.projects.first?.revokedThroughGeneration == 1)
        #expect(reconciled.projects.first?.generations.map(\.generation) == [2])
        #expect(try restartedInventory.pendingRevocations().isEmpty)
    }

    // MARK: - Recover-only runtimes (slice-4 §4.2)

    /// Every producer path on a runner, against a materialized foreign project whose key bundle
    /// was revoked: each one stops, and none of them mints a replacement.
    ///
    /// This is the whole shape of the finding. A runner holds keys another device sealed to it, so
    /// its verb is a read — but the produce paths all called `ensureKey`, which *generates* on
    /// first use. Against a revoked project that looked exactly like success: a random generation 1
    /// appeared in custody under the real project's UUID, the capture sealed a manifest with it,
    /// and the result was content no device in the fleet — the project's owner included — could
    /// ever open, published by a device that had just been cut off from that project. The gate is
    /// now the runtime's mint authority, so the tick fails closed and says why.
    @MainActor
    @Test func aRecoverOnlyRunnerProducesNothingForARevokedProject() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let keyFile = f.hydrangeaRoot
            .appendingPathComponent("keys/\(projectUUID.uuidString).key")

        // Exactly the binding the durability factory installs for a runner seam: the vault
        // aggregate is the only key source, both escrow halves are nil, custody may not mint, and
        // no producer inventory is installed at all.
        let vault = HydrangeaRunnerProjectKeyStore(
            home: f.root.appendingPathComponent("runner-home"))
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                vault.keyBytes(projectUUID: uuid, generation: generation)
                    .flatMap { try? HydrangeaCrypto.ProjectKey(bytes: $0) }
            })
        service.custody.bindMintAuthority(canMintProjectKeys: false)

        let sealedKey = Data(repeating: 0x5A, count: 32)
        let landed = HydrangeaProjectKeyBundle(
            producerDeviceID: "MAC-OWNER", producerRevision: 1,
            revisedAt: Date(timeIntervalSinceReferenceDate: 100),
            projects: [HydrangeaProjectKeyBundle.Project(
                projectUUID: projectUUID,
                generations: [.init(generation: 1, keyBytes: sealedKey)],
                activeGeneration: 1,
                revisedAt: Date(timeIntervalSinceReferenceDate: 100))])
        _ = try vault.merge(
            landed, outerUpdatedAt: landed.revisedAt,
            authenticatedProducerDeviceID: landed.producerDeviceID)

        // Keyed and materialized, the runner really does produce — so what follows is a statement
        // about the revoke rather than about a runner that never worked in the first place.
        let produced = try #require(await service.produceBaseHistoryNow(project))
        #expect(service.custody.key(for: projectUUID)?.bytes == sealedKey)
        #expect(FileManager.default.fileExists(atPath: keyFile.path))
        #expect(service.projectContentDiagnostics[projectUUID] == nil)

        // The owner revokes generation 1 fleet-wide and the runner applies §4.3's order: suppress
        // the withdrawn slots, then purge the cache and the custody file together.
        let revoked = HydrangeaProjectKeyBundle(
            producerDeviceID: "MAC-OWNER", producerRevision: 2,
            revisedAt: Date(timeIntervalSinceReferenceDate: 200),
            projects: [HydrangeaProjectKeyBundle.Project(
                projectUUID: projectUUID, generations: [], activeGeneration: 1,
                revisedAt: Date(timeIntervalSinceReferenceDate: 200),
                revokedThroughGeneration: 1,
                revokedAt: Date(timeIntervalSinceReferenceDate: 200))])
        let outcome = try vault.merge(
            revoked, outerUpdatedAt: revoked.revisedAt,
            authenticatedProducerDeviceID: revoked.producerDeviceID)
        #expect(outcome.removed == [
            HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)
        ])
        try service.custody.suppress(outcome.removed)
        #expect(try service.custody.purgeKey(projectUUID: projectUUID, generation: 1))
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))

        // Every path that writes: the two synchronous captures, the periodic passes, and the
        // session tick. A real tick, not a stubbed gate — the repository, the store and the
        // worktree are all still there and willing.
        let headsBefore = await service.store.heads(projectUUID: projectUUID)
        let session = try await makeSession(f)
        #expect(await service.produceBaseHistoryNow(project) == nil)
        #expect(await service.produceSessionHistoryNow(session) == nil)
        await service.tickProject(project)
        await service.tick(sessions: [session], projects: [project])
        await service.tickSession(session)

        // Nothing minted, nothing written, nothing claimed.
        #expect(service.custody.key(for: projectUUID) == nil)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        let keysLeft = (try? FileManager.default.contentsOfDirectory(
            atPath: f.hydrangeaRoot.appendingPathComponent("keys").path)) ?? []
        #expect(!keysLeft.contains { $0.hasPrefix(projectUUID.uuidString) })
        #expect(await service.store.heads(projectUUID: projectUUID) == headsBefore)
        #expect(headsBefore[projectLaneKey(.history)]?.manifestID == produced.manifestID)
        #expect(service.projectContentDiagnostics[projectUUID]
            == "hydrangea-project-key-unavailable")
        // And it never became a producer on the way: no inventory, so nothing to publish.
        #expect(try await service.projectKeyBundle(producerDeviceID: "runner-B") == nil)
        #expect(!FileManager.default.fileExists(atPath: f.hydrangeaRoot
            .appendingPathComponent("project-key-bundle-inventory.json").path))
    }

    private final class EscrowReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        /// Takes back reads the test itself caused (see `headsAreEmpty`).
        func discount(_ reads: Int) { lock.lock(); value -= reads; lock.unlock() }
    }

    /// Whether the store holds no heads for the project, without counting the read: the store opens
    /// its heads with the project key, a one-off `custody.key(for:)` that asks the escrow for a key
    /// that is not held. That read is the test's observation, not one the tick paths made.
    @MainActor
    private func headsAreEmpty(
        _ service: HydrangeaService, reads: () -> Int, discount: (Int) -> Void
    ) async -> Bool {
        let before = reads()
        let empty = await service.store.heads(projectUUID: projectUUID).isEmpty
        discount(reads() - before)
        return empty
    }

    /// The Keychain read on the main actor found in the Canary 1042 soak: the periodic tick asked
    /// the escrow for a project whose key was unavailable on every pass. Polling callers now let a
    /// recent miss stand for 60 s; a one-off action and a key arrival never see it.
    @MainActor
    @Test func theTickAsksTheEscrowOnceAWhileForAnUnavailableKey() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let session = try await makeSession(f)
        let counter = EscrowReadCounter()
        service.custody.bindGenerationAware(
            escrow: nil, recover: { _, _ in
                counter.increment()
                return nil
            })
        // A device that may not mint: the gate reads (`requireExistingKey`), so the missing key
        // stays missing, which is the shape of the three projects in the soak.
        service.custody.bindMintAuthority(canMintProjectKeys: false)

        // Periodic passes inside the lifetime: one escrow read in all, one log edge.
        await service.tickProject(project)
        await service.tickProject(project)
        await service.tick(sessions: [session], projects: [project])
        #expect(counter.count == 1)
        #expect(service.periodicCustodyUnavailable == [projectUUID])
        #expect(await headsAreEmpty(
            service, reads: { counter.count }, discount: { counter.discount($0) }))

        // A turn-boundary capture is a one-off: it always asks.
        await service.tickSession(session)
        #expect(counter.count == 2)

        // A key delivered by a path custody cannot see is picked up by the next tick once the
        // path forgets the miss (the app's runner-vault merge does).
        service.custody.forgetRecoveryMisses(for: projectUUID)
        await service.tickProject(project)
        #expect(counter.count == 3)

        // A key delivered through custody ends the miss on its own: the next tick uses it
        // without another escrow read, produces, and re-arms the log edge.
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x6B, count: 32))
        try service.custody.installDeliveredKey(
            delivered, projectUUID: projectUUID, generation: 1)
        await service.tickProject(project)
        #expect(counter.count == 3)
        #expect(service.periodicCustodyUnavailable.isEmpty)
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)
    }

    // MARK: - The key gate on a device that mints (the Mac shape)

    /// A stand-in for the Keychain: what a recovery answers (a key, "found nothing", or a throw)
    /// and an escrow writer that fails until told otherwise, each counting its calls.
    private final class ScriptedKeychain: @unchecked Sendable {
        enum Answer { case key(HydrangeaCrypto.ProjectKey), nothing, failure }
        enum Injected: Error { case keychain }
        private let lock = NSLock()
        private var answer: Answer
        private var escrowFails = true
        private var reads = 0
        private var writes = 0

        init(_ answer: Answer) { self.answer = answer }

        func willAnswer(_ newAnswer: Answer) {
            lock.lock()
            answer = newAnswer
            lock.unlock()
        }

        func escrowSucceeds() {
            lock.lock()
            escrowFails = false
            lock.unlock()
        }

        var readCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return reads
        }

        var writeCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return writes
        }

        /// Takes back reads the test itself caused (see `headsAreEmpty`).
        func discountReads(_ count: Int) {
            lock.lock()
            reads -= count
            lock.unlock()
        }

        func recover() throws -> HydrangeaCrypto.ProjectKey? {
            lock.lock()
            reads += 1
            let current = answer
            lock.unlock()
            switch current {
            case .key(let key): return key
            case .nothing: return nil
            case .failure: throw Injected.keychain
            }
        }

        func escrow() throws {
            lock.lock()
            writes += 1
            let fail = escrowFails
            lock.unlock()
            if fail { throw Injected.keychain }
        }

        func bind(to custody: HydrangeaKeyCustody) {
            custody.bindGenerationAware(
                escrow: { _, _, _ in try self.escrow() },
                recover: { _, _ in try self.recover() })
        }
    }

    /// On a Mac a clean "found nothing" mints at once, so what can repeat every pass is a
    /// recovery that throws (build-1041 hang reports: `tickProject -> custodyKeyEnsured ->
    /// ensureKey -> HydrangeaKeyEscrow.recover -> SecItemCopyMatching` on the main thread, on a Mac
    /// whose key directory gained no key afterwards). The polling gate asks it once per window and
    /// never mints on it; a one-off action asks every time; a recovery that answers ends it.
    @MainActor
    @Test func onAMacTheTickAsksAThrowingRecoveryOnceAWhileAndNeverMints() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let session = try await makeSession(f)
        let keychain = ScriptedKeychain(.failure)
        keychain.bind(to: service.custody)
        #expect(service.custody.canMintProjectKeys)

        // Periodic passes inside the window: one Keychain read in all, no mint, no content.
        await service.tickProject(project)
        await service.tickProject(project)
        await service.tick(sessions: [session], projects: [project])
        #expect(keychain.readCount == 1)
        #expect(keychain.writeCount == 0)
        #expect(service.periodicCustodyUnavailable == [projectUUID])
        #expect(await headsAreEmpty(
            service, reads: { keychain.readCount }, discount: { keychain.discountReads($0) }))

        // A turn-boundary capture is a one-off: it asks, and a failure still mints nothing.
        await service.tickSession(session)
        #expect(keychain.readCount == 2)
        #expect(keychain.writeCount == 0)
        #expect(await headsAreEmpty(
            service, reads: { keychain.readCount }, discount: { keychain.discountReads($0) }))

        // The Keychain answers again (unlocked, or the duplicate item resolved). A watcher capture
        // is a one-off too: it asks at once, adopts the escrowed key rather than minting, and
        // produces.
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x6C, count: 32))
        keychain.willAnswer(.key(escrowed))
        #expect(await service.captureNow(
            projectUUID: projectUUID, sessionID: nil, project: project))
        #expect(keychain.readCount == 3)
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)
        #expect(service.custody.key(for: projectUUID)?.bytes == escrowed.bytes)
        #expect(keychain.writeCount == 0)

        // The key is held: the next passes use it without the Keychain and re-arm the log edge.
        await service.tick(sessions: [session], projects: [project])
        #expect(keychain.readCount == 3)
        #expect(service.periodicCustodyUnavailable.isEmpty)
    }

    /// A slot whose escrow write failed is retried by the hit path of the gate. The polling gate
    /// retries at most once per window per slot; a one-off action retries at once; a successful
    /// write ends the retries.
    @MainActor
    @Test func onAMacTheTickRetriesAFailedEscrowWriteOnceAWhile() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let session = try await makeSession(f)
        let keychain = ScriptedKeychain(.nothing)
        keychain.bind(to: service.custody)

        // The first pass finds nothing, mints, writes the escrow at once, and the write fails.
        await service.tickProject(project)
        #expect(keychain.readCount == 1)
        #expect(keychain.writeCount == 1)
        #expect(service.custody.escrowPending(for: projectUUID))
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)

        // Periodic passes inside the window: the held key, and no further Keychain write.
        await service.tickProject(project)
        await service.tick(sessions: [session], projects: [project])
        await service.tick(sessions: [session], projects: [project])
        #expect(keychain.writeCount == 1)
        #expect(keychain.readCount == 1)
        #expect(service.custody.escrowPending(for: projectUUID))

        // A one-off action in the same window retries at once.
        await service.tickSession(session)
        #expect(keychain.writeCount == 2)

        // A successful write ends the retries for every caller.
        keychain.escrowSucceeds()
        #expect(await service.captureNow(
            projectUUID: projectUUID, sessionID: nil, project: project))
        #expect(keychain.writeCount == 3)
        #expect(!service.custody.escrowPending(for: projectUUID))
        await service.tick(sessions: [session], projects: [project])
        await service.tickSession(session)
        #expect(keychain.writeCount == 3)
        #expect(keychain.readCount == 1)
    }

    /// A watcher-triggered capture without a session is a one-off action: a recovery miss another
    /// lookup recorded a moment ago is not served to it, so a key that just reached the escrow is
    /// adopted at once instead of the capture being refused for up to 60 s.
    @MainActor
    @Test func captureNowWithoutASessionIsNeverServedARecordedMiss() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        let keychain = ScriptedKeychain(.nothing)
        keychain.bind(to: service.custody)

        // An unrelated lookup (a presence poll) records a miss for the slot.
        #expect(service.custody.keyForPresence(for: projectUUID, generation: 1) == nil)
        #expect(keychain.readCount == 1)
        // The key reaches the escrow behind custody's back (iCloud Keychain sync from the Mac
        // that minted it).
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x6D, count: 32))
        keychain.willAnswer(.key(escrowed))

        // The cadence pass is a poll: served the recorded miss, it neither reads nor mints.
        await service.tickProject(project)
        #expect(keychain.readCount == 1)
        #expect(await service.store.heads(projectUUID: projectUUID).isEmpty)

        // The watcher capture asks, adopts the escrowed key, and produces.
        #expect(await service.captureNow(
            projectUUID: projectUUID, sessionID: nil, project: project))
        #expect(keychain.readCount == 2)
        #expect(service.custody.key(for: projectUUID)?.bytes == escrowed.bytes)
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)
    }
}

/// A thread-safe owner-device seam a test can leave unresolved and resolve mid-test.
private final class ProductionOwnerResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    func value() -> String? { lock.withLock { id } }
    func install(_ id: String) { lock.withLock { self.id = id } }
}

private final class KeyReadDiagnosticRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let projectUUID: UUID
    private var storage: [HydrangeaKeyReadDiagnostic] = []

    init(projectUUID: UUID) { self.projectUUID = projectUUID }

    func record(_ diagnostic: HydrangeaKeyReadDiagnostic) {
        guard diagnostic.projectUUID == projectUUID else { return }
        lock.lock()
        storage.append(diagnostic)
        lock.unlock()
    }

    var values: [HydrangeaKeyReadDiagnostic] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
