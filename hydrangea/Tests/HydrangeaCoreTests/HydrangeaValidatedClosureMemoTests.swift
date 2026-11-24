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

    /// A blob under the project's manifests directory whose bytes do not hash to its name, read
    /// once so the store quarantines it — a removal, which bumps the removal generation.
    private func quarantineOne(root: URL, store: HydrangeaShardStore) async throws {
        let fakeID = String(repeating: "ab", count: 32)
        let dir = root.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("manifests").appendingPathComponent("ab")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not the bytes this name promises".utf8)
            .write(to: dir.appendingPathComponent(fakeID))
        #expect(await store.manifestBlob(id: fakeID, projectUUID: projectUUID) == nil)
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

    @Test func aRemovalForcesAFullWalk() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
        let chain = try await putChain(4, on: store)
        let memo = HydrangeaValidatedClosureMemo(minChainEntries: 1)
        memo.storeChain(chain, projectUUID: projectUUID, token: await token(memo, store))

        let generation = await store.contentRemovalGeneration(projectUUID: projectUUID)
        try await quarantineOne(root: root, store: store)
        #expect(await store.contentRemovalGeneration(projectUUID: projectUUID)
            == generation.map { $0 + 1 })

        let before = await store.manifestDecodeCount
        let walked = try await restore(store, memo: memo).chain(
            from: chain[3].id, projectUUID: projectUUID)
        #expect(await store.manifestDecodeCount - before == 4)
        #expect(ids(walked) == ids(chain))
        #expect(memo.stats.chainSplices == 0)
    }

    @Test func aPendingEvictionVouchesForNothingAndItsCancelStalesTheMemo() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
        let chain = try await putChain(3, on: store)
        let memo = HydrangeaValidatedClosureMemo(minChainEntries: 1)
        let before = try #require(await token(memo, store))
        memo.storeChain(chain, projectUUID: projectUUID, token: before)

        let digest = try await store.headsDigest(project: projectUUID)
        guard case .prepared(let prepared) = await store.prepareEviction(
            project: projectUUID, expectedHeadsDigest: digest)
        else {
            Issue.record("the eviction did not prepare")
            return
        }
        #expect(await store.contentRemovalGeneration(projectUUID: projectUUID) == nil)
        #expect(await token(memo, store) == nil)

        try await store.cancelEviction(prepared)
        let after = try #require(await token(memo, store))
        #expect(after != before)
        #expect(memo.chain(projectUUID: projectUUID, headID: chain[2].id, token: after) == nil)
    }

    @Test func aChainThatDoesNotDescribeItsHeadIsDroppedAndWalked() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
        let chain = try await putChain(4, on: store)
        let memo = HydrangeaValidatedClosureMemo(minChainEntries: 1)
        // Ends at chain[2] but does not start parentless: not a closure, so never spliced.
        memo.storeChain(
            Array(chain[1...2]), projectUUID: projectUUID, token: await token(memo, store))

        let before = await store.manifestDecodeCount
        let walked = try await restore(store, memo: memo).chain(
            from: chain[3].id, projectUUID: projectUUID)
        #expect(await store.manifestDecodeCount - before == 4)
        #expect(ids(walked) == ids(chain))
        #expect(memo.stats.mismatches == 1)
        #expect(memo.stats.retainedChains == 0)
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

    @Test func aClosureIsServedOnlyAtItsOwnToken() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 4)
        memo.storeClosure(
            key, proven: ["refs/heads/main": "abc"], closureLength: 7, headSnapshotSeq: 3,
            shardsVerified: true, token: token)

        #expect(memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: true)
            == ["refs/heads/main": "abc"])
        #expect(memo.stats.memoHits == 1)
        #expect(memo.stats.chainStepsSaved == 7)

        // A removal since: stale, and dropped.
        let moved = memo.token(projectUUID: projectUUID, removalGeneration: 5)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: moved, requireShards: false) == nil)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: false) == nil)
        // A pending eviction: no token, no answer.
        #expect(memo.closure(key, headSnapshotSeq: 3, token: nil, requireShards: false) == nil)
        #expect(memo.stats.memoMisses == 3)
    }

    @Test func aWalkInFlightAcrossAnInvalidationStoresNothing() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let taken = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.invalidate(projectUUID: projectUUID)
        memo.storeClosure(
            key, proven: [:], closureLength: 1, headSnapshotSeq: 3, shardsVerified: true,
            token: taken)
        let now = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: now, requireShards: false) == nil)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: taken, requireShards: false) == nil)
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

    @Test func unverifiedShardsMissOnlyForCallersThatNeedThem() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 2, headSnapshotSeq: 3, shardsVerified: false,
            token: token)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: true) == nil)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: false) != nil)
        memo.markShardsVerified(key, token: token)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: true) != nil)
    }

    @Test func bothTablesStayInsideTheirBounds() {
        let memo = HydrangeaValidatedClosureMemo(
            maxClosures: 2, maxChainEntries: 4, maxChains: 2, minChainEntries: 1)
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        let keys = (1...3).map {
            HydrangeaValidatedClosureMemo.ClosureKey(pin: pin(head: "head-\($0)"))
        }
        for key in keys {
            memo.storeClosure(
                key, proven: [:], closureLength: 1, headSnapshotSeq: 3, shardsVerified: true,
                token: token)
        }
        #expect(memo.closure(keys[0], headSnapshotSeq: 3, token: token, requireShards: false)
            == nil)
        #expect(memo.closure(keys[2], headSnapshotSeq: 3, token: token, requireShards: false)
            != nil)

        // Longer than the whole budget: not retained at all.
        let long = (1...5).map {
            (id: "x\($0)", manifest: manifest(seq: UInt64($0), parent: nil))
        }
        memo.storeChain(long, projectUUID: projectUUID, token: token)
        #expect(memo.stats.retainedChains == 0)

        // Three unrelated lanes into two slots: the least recently used goes.
        for name in ["a", "b", "c"] {
            memo.storeChain(
                [("\(name)1", manifest(seq: 1, parent: nil))], projectUUID: projectUUID,
                token: token)
            if name == "b", let token {
                _ = memo.chain(projectUUID: projectUUID, headID: "a1", token: token)
            }
        }
        #expect(memo.stats.retainedChains == 2)
        #expect(memo.stats.retainedEntries == 2)
        if let token {
            #expect(memo.chain(projectUUID: projectUUID, headID: "b1", token: token) == nil)
            #expect(memo.chain(projectUUID: projectUUID, headID: "a1", token: token) != nil)
            #expect(memo.chain(projectUUID: projectUUID, headID: "c1", token: token) != nil)
        }
    }

    @Test func theNoticeIsLoggedAtTheFirstHitThenHourly() {
        let memo = HydrangeaValidatedClosureMemo()
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(memo.takeReport(now: start) == nil)

        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: true,
            token: token)
        _ = memo.closure(key, headSnapshotSeq: 3, token: token, requireShards: true)

        let first = memo.takeReport(now: start)
        #expect(first?.contains("closureMemoHits=1") == true)
        #expect(first?.contains("chainStepsSaved=4") == true)
        #expect(memo.takeReport(now: start.addingTimeInterval(3599)) == nil)
        #expect(memo.takeReport(now: start.addingTimeInterval(3600)) != nil)
    }

    // MARK: - Miss reasons (1034 host: ~7.8 misses/min with no file changes, source unnamed)

    @Test func everyClosureMissNamesItsReason() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        func miss(_ token: HydrangeaValidatedClosureMemo.Token?, shards: Bool = false, seq: UInt64 = 3) {
            #expect(
                memo.closure(key, headSnapshotSeq: seq, token: token, requireShards: shards) == nil)
        }
        #expect(memo.stats.missBy.summary == nil)
        #expect(!memo.stats.summary.contains("closureMemoMissBy"))

        // notEligible: no token (an eviction pending, or no removal generation to stamp with).
        miss(nil)
        // keyMiss: nothing proved under this key yet.
        let first = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        miss(first)
        // shardsUnverified: a current entry the shard-checking caller cannot use.
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: false,
            token: first)
        miss(first, shards: true)
        // headMismatch: the store's head position disagrees; the project is dropped.
        miss(first, seq: 9)
        // keyMiss again? No: the invalidation that mismatch caused names the next miss epochBumped.
        miss(first)
        // removalStale: stored at one removal generation, asked at the next.
        let epoch = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: true,
            token: epoch)
        let afterRemoval = memo.token(projectUUID: projectUUID, removalGeneration: 1)
        miss(afterRemoval)

        let by = memo.stats.missBy
        #expect(by.notEligible == 1)
        #expect(by.keyMiss == 1)
        #expect(by.shardsUnverified == 1)
        #expect(by.headMismatch == 1)
        #expect(by.epochBumped == 1)
        #expect(by.removalStale == 1)
        // The reasons add up to the misses, and the summary prints them in a fixed order.
        #expect(by.closureMissTotal == memo.stats.memoMisses)
        #expect(memo.stats.memoMisses == 6)
        #expect(
            memo.stats.summary.contains(
                "closureMemoMissBy=[notEligible=1,keyMiss=1,removalStale=1,epochBumped=1,"
                    + "headMismatch=1,shardsUnverified=1]"))
        // The aggregate the footprint line prints carries the same counters.
        #expect(HydrangeaValidatedClosureMemo.processStats.missBy.notEligible >= 1)
    }

    @Test func aGCPassInvalidationIsNamedEpochBumpedForEachDroppedKeyOnce() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: true,
            token: token)
        memo.invalidate(projectUUID: projectUUID)
        let fresh = memo.token(projectUUID: projectUUID, removalGeneration: 0)

        // The first lookup after the invalidation reads epochBumped, the next keyMiss.
        #expect(memo.closure(key, headSnapshotSeq: 3, token: fresh, requireShards: false) == nil)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: fresh, requireShards: false) == nil)
        #expect(memo.stats.missBy.epochBumped == 1)
        #expect(memo.stats.missBy.keyMiss == 1)

        // Re-storing the key clears any pending name, and a hit counts no miss reason.
        memo.invalidate(projectUUID: projectUUID)
        let again = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: true,
            token: again)
        #expect(memo.closure(key, headSnapshotSeq: 3, token: again, requireShards: true) != nil)
        #expect(memo.stats.missBy.closureMissTotal == 2)
    }

    @Test func aStaleEntryUnderAnOlderTokenEpochIsNamedEpochBumped() {
        let memo = HydrangeaValidatedClosureMemo()
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin())
        let old = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.invalidate(projectUUID: projectUUID)
        let current = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        memo.storeClosure(
            key, proven: [:], closureLength: 4, headSnapshotSeq: 3, shardsVerified: true,
            token: current)
        // A walk that began before the invalidation asks with its old token.
        #expect(memo.closure(key, headSnapshotSeq: 3, token: old, requireShards: false) == nil)
        #expect(memo.stats.missBy.epochBumped == 1)
        #expect(memo.stats.missBy.removalStale == 0)
    }

    @Test func chainBudgetPressureIsCountedBesideTheMissesButIsNotAMiss() {
        let memo = HydrangeaValidatedClosureMemo(
            maxClosures: 4, maxChainEntries: 4, maxChains: .max, minChainEntries: 1)
        let token = memo.token(projectUUID: projectUUID, removalGeneration: 0)
        // Longer than the whole budget: declined.
        let long = (1...5).map {
            (id: "x\($0)", manifest: manifest(seq: UInt64($0), parent: nil))
        }
        memo.storeChain(long, projectUUID: projectUUID, token: token)
        #expect(memo.stats.missBy.chainNotRetained == 1)
        // Two chains that fill the budget, then a third that evicts one of them.
        for name in ["a", "b", "c"] {
            memo.storeChain(
                (1...2).map { (id: "\(name)\($0)", manifest: manifest(seq: UInt64($0), parent: nil)) },
                projectUUID: projectUUID, token: token)
        }
        #expect(memo.stats.missBy.chainNotRetained == 2)
        #expect(memo.stats.memoMisses == 0)
        #expect(memo.stats.missBy.closureMissTotal == 0)
        #expect(memo.stats.summary.contains("closureMemoMissBy=[chainNotRetained=2]"))
    }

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

    /// The producer's proof of its own lane: once proved, a pass over the unchanged lane opens
    /// only head manifests — six of them, no chain step: the classifier's two exact opens, the pin
    /// proof the classifier runs on `.ready` (two), and the pin proof `existingDurablePin` runs
    /// itself (two). The closure is consulted three times (the classifier's probe, its pin proof,
    /// the pin proof) and answers each from the memo.
    @MainActor
    @Test func anUnchangedOwnLaneIsProvedWithoutAWalk() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f, owner: OwnerBox())
        let pin = try await produceThreeCaptures(f, service)
        let length = try await closureLength(service, pin)
        #expect(length >= 3)
        let memo = service.validatedClosureMemo
        memo.invalidate(projectUUID: projectUUID)

        let base = memo.stats
        let cold = await service.store.manifestDecodeCount
        let first = try await service.existingDurablePin(for: makeProject(f))
        let coldDecodes = await service.store.manifestDecodeCount - cold
        #expect(memo.stats.memoMisses - base.memoMisses == 2)
        #expect(memo.stats.chainSplices - base.chainSplices == 1)

        let warmBase = memo.stats
        let warm = await service.store.manifestDecodeCount
        let second = try await service.existingDurablePin(for: makeProject(f))
        let warmDecodes = await service.store.manifestDecodeCount - warm
        #expect(warmDecodes == 6)
        #expect(coldDecodes - warmDecodes == length)
        #expect(memo.stats.memoHits - warmBase.memoHits == 3)
        #expect(memo.stats.memoMisses == warmBase.memoMisses)
        #expect(first != nil)
        #expect(second == first)
        #expect(second?.history == pin.history)
    }

    /// The follower: a foreign writer's unchanged head costs its two head opens and no chain step,
    /// and the pin it serves is the one a service with an empty memo builds.
    @MainActor
    @Test func theFollowerDoesNoChainStepsOverAnUnchangedHead() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = OwnerBox()
        let service = makeService(f, owner: owner)
        let produced = try await produceThreeCaptures(f, service)
        let length = try await closureLength(service, produced)
        owner.owner = "host-B"
        let memo = service.validatedClosureMemo
        memo.invalidate(projectUUID: projectUUID)

        let cold = await service.store.manifestDecodeCount
        let first = try await service.followablePins(projectUUID: projectUUID)
        #expect(await service.store.manifestDecodeCount - cold == 2 + length)
        #expect(first.count == 1)

        let base = memo.stats
        let warm = await service.store.manifestDecodeCount
        let second = try await service.followablePins(projectUUID: projectUUID)
        #expect(await service.store.manifestDecodeCount - warm == 2)
        #expect(memo.stats.memoHits - base.memoHits == 1)
        #expect(memo.stats.chainStepsSaved - base.chainStepsSaved == length)
        #expect(second == first)

        let fresh = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { "host-B" })
        #expect(try await fresh.followablePins(projectUUID: projectUUID) == second)
    }

    /// A head that moved is spliced onto the validated chain, and what the follower then serves is
    /// still exactly what an empty memo builds.
    @MainActor
    @Test func anAdvancedHeadIsSplicedAndServesTheFreshPin() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = OwnerBox()
        let service = makeService(f, owner: owner)
        _ = try await produceThreeCaptures(f, service)
        let memo = service.validatedClosureMemo

        let splices = memo.stats.chainSplices
        try await f.commit("fourth")
        let advanced = try await service.captureProjectForDispatch(makeProject(f))
        #expect(memo.stats.chainSplices > splices)

        owner.owner = "host-B"
        let followed = try await service.followablePins(projectUUID: projectUUID)
        #expect(followed.first?.history == advanced.history)
        let fresh = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { "host-B" })
        #expect(try await fresh.followablePins(projectUUID: projectUUID) == followed)
    }

    @MainActor
    @Test func aGCPassAndARemovalEachForceARewalk() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = OwnerBox()
        let service = makeService(f, owner: owner)
        let produced = try await produceThreeCaptures(f, service)
        let length = try await closureLength(service, produced)
        owner.owner = "host-B"
        let memo = service.validatedClosureMemo
        let pins = try await service.followablePins(projectUUID: projectUUID)

        func decodesForOnePass() async throws -> Int {
            let before = await service.store.manifestDecodeCount
            #expect(try await service.followablePins(projectUUID: projectUUID) == pins)
            return await service.store.manifestDecodeCount - before
        }
        #expect(try await decodesForOnePass() == 2)

        let invalidations = memo.stats.invalidations
        let report = await service.collectGarbage(
            projectUUID: projectUUID, mode: .orphanOnly, now: Date())
        let skipped: [HydrangeaGCOutcome] = [.skippedBusy, .skippedKeyMissing, .reportOnly]
        #expect(!skipped.contains(report.outcome))
        #expect(memo.stats.invalidations == invalidations + 1)
        #expect(try await decodesForOnePass() == 2 + length)
        #expect(try await decodesForOnePass() == 2)

        try await quarantineOne(root: f.hydrangeaRoot, store: service.store)
        #expect(try await decodesForOnePass() == 2 + length)
        #expect(try await decodesForOnePass() == 2)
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
