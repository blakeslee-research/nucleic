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

    // MARK: - Enrollment (honest inability, §17.6)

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

    // MARK: - Viewer snapshot (§12)

    // MARK: - Archive-time retirement (§7.4)

    // MARK: - Stage 2a checkpoint transaction on the produce path (§10)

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

    // MARK: - Producer key inventory (slice-4 §3.1)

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

    // MARK: - The key gate on a device that mints (the Mac shape)

}
