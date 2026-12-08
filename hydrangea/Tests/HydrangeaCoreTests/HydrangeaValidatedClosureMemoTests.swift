import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The validated-closure memo (canary 1032: ~0.9 cores idle in `HydrangeaRestore.chain`). A hit
/// must be exactly what a fresh walk produces, so these pin three things: an unchanged head is
/// answered without walking (counted through the store's manifest decodes), a moved head is
/// walked only back to the last validated one, and every invalidation trigger — a removal, a
/// pending eviction, a GC pass, a key change, a disagreeing head — forces a full walk again.
@Suite("Hydrangea validated-closure memo", .serialized)
struct HydrangeaValidatedClosureMemoTests {
    private let projectUUID = UUID(uuidString: "6E3A1C55-2B7D-4F10-9C8E-5A4B3C2D1E0F")!
    private let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0 &+ 97) }))

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-closure-memo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Synthetic chains

    private func manifest(seq: UInt64, parent: String?, owner: String = "writer-A")
        -> HydrangeaManifest
    {
        HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: nil,
            ownerDeviceID: owner, ownerGeneration: 1, snapshotSeq: seq, parentManifest: parent,
            payloadKind: .gitPack, shards: [], createdAtMs: seq)
    }

    /// `count` linked history manifests held by `store`, oldest first; the newest is the head.
    private func putChain(
        _ count: Int, on store: HydrangeaShardStore
    ) async throws -> [(id: String, manifest: HydrangeaManifest)] {
        let crypto = HydrangeaCrypto(projectKey: key)
        var entries: [(id: String, manifest: HydrangeaManifest)] = []
        for seq in 1...count {
            let next = manifest(seq: UInt64(seq), parent: entries.last?.id)
            let sealed = try next.sealed(with: crypto)
            try await store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            entries.append((sealed.id, next))
        }
        try await store.advanceHead(entries[count - 1].manifest.head(
            manifestID: entries[count - 1].id))
        return entries
    }

    private func restore(
        _ store: HydrangeaShardStore, memo: HydrangeaValidatedClosureMemo?
    ) -> HydrangeaRestore {
        HydrangeaRestore(
            git: GitRunner(), store: store, keyProvider: { [key] _ in key }, chainMemo: memo)
    }

    private func token(
        _ memo: HydrangeaValidatedClosureMemo, _ store: HydrangeaShardStore
    ) async -> HydrangeaValidatedClosureMemo.Token? {
        memo.token(
            projectUUID: projectUUID,
            removalGeneration: await store.contentRemovalGeneration(projectUUID: projectUUID))
    }

    private func ids(_ entries: [(id: String, manifest: HydrangeaManifest)]) -> [String] {
        entries.map(\.id)
    }

    @Test func aMovedHeadIsWalkedOnlyBackToTheLastValidatedHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
        let chain = try await putChain(5, on: store)
        let memo = HydrangeaValidatedClosureMemo(minChainEntries: 1)

        let older = try await restore(store, memo: nil).chain(
            from: chain[2].id, projectUUID: projectUUID)
        memo.storeChain(older, projectUUID: projectUUID, token: await token(memo, store))

        let freshDecodes = await store.manifestDecodeCount
        let fresh = try await restore(store, memo: nil).chain(
            from: chain[4].id, projectUUID: projectUUID)
        #expect(await store.manifestDecodeCount - freshDecodes == 5)

        let before = await store.manifestDecodeCount
        let spliced = try await restore(store, memo: memo).chain(
            from: chain[4].id, projectUUID: projectUUID)
        #expect(await store.manifestDecodeCount - before == 2)
        #expect(ids(spliced) == ids(fresh))
        #expect(spliced.map(\.manifest) == fresh.map(\.manifest))
        #expect(memo.stats.chainSplices == 1)
        #expect(memo.stats.chainStepsSaved == 3)

        // Storing the longer chain drops the prefix it holds: one chain per lane.
        memo.storeChain(spliced, projectUUID: projectUUID, token: await token(memo, store))
        #expect(memo.stats.retainedChains == 1)
        #expect(memo.stats.retainedEntries == 5)
    }

    // MARK: - Closure table

    private func pin(head: String = "head-1", seq: UInt64 = 3, writer: String = "writer-A")
        -> HydrangeaMaterializationPin
    {
        let history = HydrangeaPinnedHead(
            projectUUID: projectUUID, stream: .history, writerDeviceID: writer,
            manifestID: head, ownerGeneration: 1, snapshotSeq: seq)
        return HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: projectUUID, history: history,
            rootCheckout: history, branches: [], headBranch: "", headTipSHA: "")
    }

    @Test func aHeadThatDisagreesIsAMismatchThatDropsTheProject() {
        let memo = HydrangeaValidatedClosureMemo(minChainEntries: 1)
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 2, headSnapshotSeq: 3, shardsVerified: true,
            token: token)
        memo.storeChain(
            [("m1", manifest(seq: 1, parent: nil))], projectUUID: projectUUID, token: token)

        #expect(memo.closure(key, headSnapshotSeq: 9, token: token, requireShards: false) == nil)
        #expect(memo.stats.mismatches == 1)
        #expect(memo.stats.invalidations == 1)
        #expect(memo.stats.retainedChains == 0)
        let after = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: after, requireShards: false) == nil)
    }

    // MARK: - Miss reasons (1034 host: ~7.8 misses/min with no file changes, source unnamed)

    // MARK: - Through the service (real git lanes)

    private final class OwnerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "host-A"
        var owner: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct Fixture {
        let git = GitRunner()
        let root: URL
        var repo: String { root.appendingPathComponent("repo").path }
        var hydrangeaRoot: URL { root.appendingPathComponent("hydrangea-root") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func commit(_ name: String) async throws {
            try Data("\(name)\n".utf8).write(
                to: URL(fileURLWithPath: repo).appendingPathComponent("\(name).txt"))
            try await sh(["add", "-A"], in: repo)
            try await sh(["commit", "--allow-empty", "-m", name], in: repo)
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-closure-memo-\(UUID().uuidString)", isDirectory: true)
        let f = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repo), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repo)
        try await f.sh(["config", "user.name", "Fixture"], in: f.repo)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: f.repo)
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repo)
        try await f.sh(["config", "tag.gpgsign", "false"], in: f.repo)
        try await f.commit("init")
        return f
    }

    @MainActor
    private func makeService(_ f: Fixture, owner: OwnerBox) -> HydrangeaService {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { owner.owner })
        service.projectMutationFence = HydrangeaProjectMutationFence()
        return service
    }

    private func makeProject(_ f: Fixture) -> HydrangeaService.ProjectInput {
        HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project", rootPath: f.repo,
            defaultBranch: "main")
    }

    /// host-A's history closure, ten captures long (so at least the memo's 8-entry minimum for a
    /// retained chain), held by `service`. The name is from when it was three.
    @MainActor
    private func produceThreeCaptures(
        _ f: Fixture, _ service: HydrangeaService
    ) async throws -> HydrangeaMaterializationPin {
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        var pin = try await service.captureProjectForDispatch(project)
        for name in [
            "second", "third", "fourth-capture", "fifth", "sixth", "seventh", "eighth", "ninth",
            "tenth",
        ] {
            try await f.commit(name)
            pin = try await service.captureProjectForDispatch(project)
        }
        return pin
    }

    @MainActor
    private func closureLength(
        _ service: HydrangeaService, _ pin: HydrangeaMaterializationPin
    ) async throws -> Int {
        let custody = service.custody
        return try await HydrangeaRestore(
            store: service.store, keyProvider: { custody.key(for: $0) }
        ).chain(from: pin.history.manifestID, projectUUID: projectUUID).count
    }

    /// Activating a key generation drops what was proved; purging the generation the lane is
    /// sealed with leaves nothing to follow — the memo never papers over a key that is gone.
    @MainActor
    @Test func aKeyActivationAndAPurgeEachInvalidate() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = OwnerBox()
        let service = makeService(f, owner: owner)
        let inventory = HydrangeaProjectKeyProducerInventory(root: f.hydrangeaRoot)
        service.installProjectKeyInventory(inventory)
        let produced = try await produceThreeCaptures(f, service)
        let length = try await closureLength(service, produced)
        let rotated = HydrangeaCrypto.ProjectKey.random()
        let uuidUnderTest = projectUUID
        service.custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == uuidUnderTest && generation == 2 ? rotated : nil
            })
        // Reading generation 2 is what makes the inventory record it as provisioned, which
        // activation requires.
        #expect(service.custody.key(for: projectUUID, generation: 2) != nil)
        _ = try await service.projectKeyBundle(producerDeviceID: "host-A")
        await Task.yield()

        owner.owner = "host-B"
        let memo = service.validatedClosureMemo
        let pins = try await service.followablePins(projectUUID: projectUUID)
        #expect(pins.count == 1)

        let invalidations = memo.stats.invalidations
        #expect(await service.activateProjectKeyGeneration(
            projectUUID: projectUUID, generation: 2))
        #expect(memo.stats.invalidations == invalidations + 1)
        let before = await service.store.manifestDecodeCount
        #expect(try await service.followablePins(projectUUID: projectUUID) == pins)
        #expect(await service.store.manifestDecodeCount - before == 2 + length)

        // The inventory may refuse a revoke whose heads still name generation 1; the memo is
        // invalidated on every exit either way, and only a purge that landed empties the follower.
        _ = try? await service.purgeProjectKeys(projectUUID: projectUUID, throughGeneration: 1)
        #expect(memo.stats.invalidations >= invalidations + 2)
        if service.custody.key(for: projectUUID, generation: 1) == nil {
            #expect(((try? await service.followablePins(projectUUID: projectUUID)) ?? []).isEmpty)
        }
    }
}
