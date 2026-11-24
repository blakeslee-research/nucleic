import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The persisted GC graph cache (1042): a fresh store seeds its graph from the file a previous
/// store wrote, so the first pass after a relaunch decodes only what changed — and decides
/// exactly what an uncached pass decides. Anything wrong with the file is ignored and removed.
@Suite("Hydrangea GC persisted graph cache")
struct HydrangeaGCGraphCacheTests {
    private let projectUUID = UUID(uuidString: "3C9A7E21-5B4D-4F60-8A71-92B3C4D5E6F7")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    // MARK: - Fixture plumbing

    /// A store as a relaunched process would build it, with every stamp counted as settled (the
    /// settle rule has tests of its own) and no unchanged mark recorded.
    private func makeStore(
        root: URL, key storeKey: HydrangeaCrypto.ProjectKey? = nil, persist: Bool = true
    ) async -> HydrangeaShardStore {
        let held = storeKey ?? key
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in held })
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        await store.setGarbageCollectionGraphCachePersistence(enabled: persist)
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
        return store
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-gc-graph-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func projectDir(_ root: URL) -> URL {
        root.appendingPathComponent(projectUUID.uuidString, isDirectory: true)
    }

    private func blobURL(root: URL, kind: String, id: String) -> URL {
        projectDir(root).appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id)
    }

    private func cacheURL(_ root: URL) -> URL {
        HydrangeaGCGraphCacheFile.url(root: root, project: projectUUID)
    }

    private func putShard(
        _ store: HydrangeaShardStore, payload: String
    ) async throws -> HydrangeaManifest.ShardRef {
        let sealed = try crypto.seal(Data(payload.utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return .init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))
    }

    @discardableResult
    private func putManifest(
        _ store: HydrangeaShardStore, sessionID: String, seq: UInt64,
        parent: String? = nil, shards: [HydrangeaManifest.ShardRef]
    ) async throws -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .history, sessionID: sessionID,
            ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: shards,
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return (sealed.id, manifest)
    }

    struct Fixture {
        var headIDs: [String] = []
        var orphanIDs: [String] = []
        var manifestCount: Int { headIDs.count + orphanIDs.count }
    }

    /// A headed chain of three manifests, `orphans` unreferenced manifests with a shard each, and
    /// four shard blobs no manifest references.
    private func buildFixture(_ store: HydrangeaShardStore, orphans: Int = 6) async throws -> Fixture {
        var fixture = Fixture()
        var parent: String?
        var last: (id: String, manifest: HydrangeaManifest)?
        for seq in 1...3 {
            let shard = try await putShard(store, payload: "head-\(seq)")
            let entry = try await putManifest(
                store, sessionID: "h", seq: UInt64(seq), parent: parent, shards: [shard])
            parent = entry.id
            last = entry
            fixture.headIDs.append(entry.id)
        }
        let head = try #require(last)
        try await store.advanceHead(head.manifest.head(manifestID: head.id))
        for index in 0..<orphans {
            let shard = try await putShard(store, payload: "orphan-\(index)")
            let entry = try await putManifest(
                store, sessionID: "orphan-\(index)", seq: 1, shards: [shard])
            fixture.orphanIDs.append(entry.id)
        }
        for index in 0..<4 {
            _ = try await putShard(store, payload: "loose-\(index)")
        }
        return fixture
    }

    /// Blob files under the project (manifests and objects), relative to it.
    private func blobFiles(_ root: URL) throws -> Set<String> {
        let base = projectDir(root)
        let fm = FileManager.default
        guard fm.fileExists(atPath: base.path) else { return [] }
        var files = Set<String>()
        for sub in try fm.subpathsOfDirectory(atPath: base.path)
        where sub.hasPrefix("manifests/") || sub.hasPrefix("objects/") {
            let path = base.appendingPathComponent(sub).path
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { continue }
            files.insert(sub)
        }
        return files
    }

    /// Writes the cache for the fixture's project: one pass of a store, then its save.
    private func saveCache(_ store: HydrangeaShardStore, root: URL) async throws {
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let lines = await store.garbageCollectionGraphCacheSettled()
        #expect(lines.contains { $0.contains(" saved ") })
        #expect(FileManager.default.fileExists(atPath: cacheURL(root).path))
    }

    private func passStats(_ store: HydrangeaShardStore) async throws -> HydrangeaGCPassStats {
        try #require(await store.garbageCollectionPassStats(project: projectUUID))
    }

    private func patch(_ url: URL, at offset: Int, _ change: (inout UInt8) -> Void) throws {
        var bytes = [UInt8](try Data(contentsOf: url))
        change(&bytes[offset])
        try Data(bytes).write(to: url)
    }

    private func truncate(_ url: URL, to length: Int) throws {
        let bytes = try Data(contentsOf: url)
        try bytes.prefix(length).write(to: url)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func claim() -> Bool { lock.withLock { defer { value = true }; return !value } }
    }

    // MARK: - Save, load, and the same decisions

    @Test func aRelaunchedStoreSeedsFromTheCacheDecodesNothingAndSweepsLikeAnUncachedPass() async throws {
        let root = try tempRoot()
        let uncachedRoot = try tempRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: uncachedRoot)
        }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        // The uncached reference gets the same files before any pass runs.
        try FileManager.default.copyItem(at: projectDir(root), to: projectDir(uncachedRoot))
        try await saveCache(first, root: root)
        #expect(try await passStats(first).cacheSeeded == 0)

        let policy = HydrangeaRetention(sweepMinAge: 0, quarantineMinAge: 0)
        let now = Date().addingTimeInterval(120)
        let relaunched = await makeStore(root: root)
        let cached = await relaunched.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly, now: now)
        let stats = try await passStats(relaunched)
        #expect(cached.outcome == .completed)
        #expect(stats.decodedThisPass == 0)
        #expect(stats.manifests == fixture.manifestCount)
        #expect(stats.cacheSeeded == fixture.manifestCount)
        #expect(stats.cacheSeeded == stats.graphNodes)
        #expect(stats.line.contains(" graphNodes=\(stats.graphNodes) cacheSeeded=\(stats.cacheSeeded)"))
        let lines = await relaunched.garbageCollectionGraphCacheLines()
        #expect(lines.contains {
            $0.hasPrefix("gc graph cache: project=\(projectUUID.uuidString.prefix(8)) loaded "
                + "\(fixture.manifestCount) nodes in ") && $0.hasSuffix(" B)")
        })

        let uncachedStore = await makeStore(root: uncachedRoot, persist: false)
        let uncached = await uncachedStore.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly, now: now)
        #expect(try await passStats(uncachedStore).decodedThisPass == fixture.manifestCount)
        #expect(cached.outcome == uncached.outcome)
        #expect(cached.manifestFilesRemoved == uncached.manifestFilesRemoved)
        #expect(cached.shardFilesRemoved == uncached.shardFilesRemoved)
        #expect(cached.manifestFilesRemoved == fixture.orphanIDs.count)
        #expect(cached.shardFilesRemoved == fixture.orphanIDs.count + 4)
        #expect(try blobFiles(root) == blobFiles(uncachedRoot))
    }

    /// The footprint readings a test scripts: each call returns the next value, the last one
    /// forever after.
    private final class Footprints: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [UInt64]
        init(_ values: [UInt64]) { self.values = values }
        func next() -> UInt64 {
            lock.withLock { values.count > 1 ? values.removeFirst() : values[0] }
        }
    }

    /// 1043: the first pass over a persisted cache reported the seed as its own memory (1042:
    /// `peakFootprintDeltaBytes=296452336`, 45% over the cold pass's, with the 296,523-node graph
    /// built from the file in it). A pass that seeds takes the footprint right after the seed:
    /// `seedDeltaBytes` is the change across it and the peak is measured from there.
    @Test func theSeedIsReportedApartAndTheFirstPassPeakExcludesIt() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        _ = try await buildFixture(first)
        try await saveCache(first, root: root)

        // Reading 1 is the pass's start, reading 2 the one right after the seed (10,000 bytes
        // higher: the seed's), then the pass climbs a further 500 and stays there.
        let footprints = Footprints([1_000, 11_000, 11_500])
        let relaunched = await makeStore(root: root)
        await relaunched.setGarbageCollectionFootprintReader { footprints.next() }
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded > 0)
        #expect(stats.seedDeltaBytes == 10_000)
        #expect(stats.peakFootprintDeltaBytes == 500)
        // The peak sample came after the seed, with the seeded graph in it.
        #expect(stats.graphBytesAtPeak > 0)
        // By name: the fields come after `cacheSeeded=` and before `abortedAt=` (none here).
        let line = stats.line
        let seeded = try #require(line.range(of: " cacheSeeded="))
        let seedField = try #require(line.range(of: " seedDeltaBytes=10000 "))
        #expect(seeded.upperBound <= seedField.lowerBound)
        #expect(line.contains(" peakFootprintDeltaBytes=500 "))
        #expect(line.contains(" graphBytesAtPeak=\(stats.graphBytesAtPeak) "))

        // A second pass of the same process seeds nothing, takes no extra reading for it, and
        // is measured from its own start.
        let later = Footprints([20_000, 20_300])
        await relaunched.setGarbageCollectionFootprintReader { later.next() }
        _ = await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly)
        let again = try await passStats(relaunched)
        #expect(again.seedDeltaBytes == 0)
        #expect(again.peakFootprintDeltaBytes == 300)

        // A store with no file seeds nothing either: its first reading is the baseline.
        let emptyRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: emptyRoot) }
        let cold = await makeStore(root: emptyRoot)
        _ = try await buildFixture(cold)
        let coldFootprints = Footprints([5_000, 5_700])
        await cold.setGarbageCollectionFootprintReader { coldFootprints.next() }
        _ = await cold.collectGarbage(project: projectUUID, mode: .reportOnly)
        let coldStats = try await passStats(cold)
        #expect(coldStats.cacheSeeded == 0)
        #expect(coldStats.seedDeltaBytes == 0)
        #expect(coldStats.peakFootprintDeltaBytes == 700)
    }

    @Test func aManifestRewrittenAfterTheSaveIsDecodedAgain() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        try await saveCache(first, root: root)

        // Same bytes, new stamp: the ctime moves with the write and the mtime is set elsewhere.
        let url = blobURL(root: root, kind: "manifests", id: fixture.orphanIDs[0])
        try await Task.sleep(for: .milliseconds(50))
        try Data(contentsOf: url).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: url.path)

        let relaunched = await makeStore(root: root)
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded == fixture.manifestCount)
        #expect(stats.decodedThisPass == 1)
        #expect(stats.manifests == fixture.manifestCount)
    }

    @Test func aManifestAddedAfterTheSaveIsDecoded() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        try await saveCache(first, root: root)
        let added = try await putManifest(first, sessionID: "added", seq: 1, shards: [])

        let relaunched = await makeStore(root: root)
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded == fixture.manifestCount)
        #expect(stats.decodedThisPass == 1)
        #expect(stats.manifests == fixture.manifestCount + 1)
        let graph = try #require(await relaunched.cachedManifestGraph(project: projectUUID))
        #expect(graph.presentNode(added.id) != nil)
    }

    @Test func aManifestRemovedAfterTheSaveDropsItsNode() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        try await saveCache(first, root: root)
        let removed = fixture.orphanIDs[1]
        try FileManager.default.removeItem(at: blobURL(root: root, kind: "manifests", id: removed))

        let relaunched = await makeStore(root: root)
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded == fixture.manifestCount)
        #expect(stats.decodedThisPass == 0)
        #expect(stats.manifests == fixture.manifestCount - 1)
        let graph = try #require(await relaunched.cachedManifestGraph(project: projectUUID))
        #expect(graph.presentNode(removed) == nil)
        #expect(graph.presentCount == fixture.manifestCount - 1)
    }

    @Test func aRemovedHeadParentStillBlocksTheRelaunchedPass() async throws {
        // The cached node must not complete the head's closure once its file is gone.
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        try await saveCache(first, root: root)
        try FileManager.default.removeItem(
            at: blobURL(root: root, kind: "manifests", id: fixture.headIDs[0]))

        let relaunched = await makeStore(root: root)
        let report = await relaunched.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .blockedIncompleteHead)
        #expect(report.blockedReason == .init(code: .incompleteHead, manifestID: fixture.headIDs[0]))
        #expect(report.manifestFilesRemoved == 0 && report.shardFilesRemoved == 0)
    }

    // MARK: - Ignored files

    /// Loads the file as the first pass would, and returns why it was ignored (nil when loaded).
    private func ignoredReason(
        root: URL, key loadKey: HydrangeaCrypto.ProjectKey? = nil
    ) -> String? {
        switch HydrangeaGCGraphCacheFile.load(project: projectUUID, key: loadKey ?? key, root: root) {
        case .loaded: return nil
        case .missing: return "missing"
        case .ignored(let reason): return reason
        }
    }

    @Test func aCorruptTruncatedShortWrongVersionWrongProjectOrWrongKeyFileIsIgnoredAndRemoved() async throws {
        let otherKey = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x5A, count: 32))
        struct Case {
            var name: String
            var expected: String?
            var mutate: (URL) throws -> Void
        }
        let headerSize = HydrangeaGCGraphCacheFile.headerSize
        let cases: [Case] = [
            Case(name: "checksum", expected: "checksum") { url in
                let size = try Data(contentsOf: url).count
                try patch(url, at: size - 1) { $0 ^= 0xFF }
            },
            Case(name: "corrupt body", expected: nil) { url in
                let size = try Data(contentsOf: url).count
                try patch(url, at: headerSize + (size - headerSize - 32) / 2) { $0 ^= 0xFF }
            },
            Case(name: "truncated", expected: nil) { url in
                let size = try Data(contentsOf: url).count
                try truncate(url, to: headerSize + (size - headerSize) / 2)
            },
            Case(name: "short", expected: "short") { url in try truncate(url, to: 40) },
            Case(name: "wrong version", expected: "wrongVersion") { url in
                try patch(url, at: HydrangeaGCGraphCacheFile.versionOffset) { $0 = 99 }
            },
            Case(name: "wrong project", expected: "wrongProject") { url in
                try patch(url, at: HydrangeaGCGraphCacheFile.projectOffset) { $0 ^= 0xFF }
            },
        ]
        for testCase in cases {
            let root = try tempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let first = await makeStore(root: root)
            _ = try await buildFixture(first, orphans: 3)
            try await saveCache(first, root: root)
            try testCase.mutate(cacheURL(root))
            let reason = ignoredReason(root: root)
            #expect(reason != nil, "\(testCase.name) was loaded")
            if let expected = testCase.expected {
                #expect(reason == expected, "\(testCase.name): \(reason ?? "loaded")")
            }
            #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path), "\(testCase.name)")
        }

        // Another key: ignored and removed as well.
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        _ = try await buildFixture(first, orphans: 3)
        try await saveCache(first, root: root)
        #expect(ignoredReason(root: root, key: otherKey) == "wrongKey")
        #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path))
    }

    @Test func aPassOverACorruptFileWarmsFromDiskAndLogsWhy() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        let fixture = try await buildFixture(first)
        try await saveCache(first, root: root)
        try patch(cacheURL(root), at: HydrangeaGCGraphCacheFile.versionOffset) { $0 = 7 }

        let relaunched = await makeStore(root: root)
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded == 0)
        #expect(stats.decodedThisPass == fixture.manifestCount)
        let lines = await relaunched.garbageCollectionGraphCacheSettled()
        #expect(lines.first == "gc graph cache: project=\(projectUUID.uuidString.prefix(8))"
            + " ignored (wrongVersion)")
        // The pass that warmed from disk wrote a good file again.
        #expect(lines.contains { $0.contains(" saved \(fixture.manifestCount) nodes ") })
        #expect(ignoredReason(root: root) == nil)
    }

    @Test func aWrongKeyStoreIgnoresAndRemovesTheFile() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await makeStore(root: root)
        _ = try await buildFixture(first, orphans: 2)
        try await saveCache(first, root: root)

        let otherKey = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x5A, count: 32))
        let rekeyed = await makeStore(root: root, key: otherKey)
        let report = await rekeyed.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(try await passStats(rekeyed).cacheSeeded == 0)
        let lines = await rekeyed.garbageCollectionGraphCacheSettled()
        #expect(lines.contains { $0.hasSuffix(" ignored (wrongKey)") })
        #expect(!lines.contains { $0.contains(" saved ") })
        #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path))
    }

    // MARK: - Kill switch

    @Test func theKillSwitchDisablesLoadingAndSaving() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        // Off: a completed pass writes nothing.
        let disabledWriter = await makeStore(root: root, persist: false)
        let fixture = try await buildFixture(disabledWriter)
        #expect(await disabledWriter.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let disabledLines = await disabledWriter.garbageCollectionGraphCacheSettled()
        #expect(disabledLines == [
            "gc graph cache: project=\(projectUUID.uuidString.prefix(8)) ignored (disabled)",
        ])
        #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path))

        // On: written.
        try await saveCache(await makeStore(root: root), root: root)
        let written = try Data(contentsOf: cacheURL(root))

        // Off: the file is neither read nor rewritten nor removed.
        let disabledReader = await makeStore(root: root, persist: false)
        #expect(await disabledReader.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(disabledReader)
        #expect(stats.cacheSeeded == 0)
        #expect(stats.decodedThisPass == fixture.manifestCount)
        await disabledReader.garbageCollectionGraphCacheSettled()
        #expect(try Data(contentsOf: cacheURL(root)) == written)
    }

    // MARK: - Size

    @Test func theFileStaysWithinTwoHundredBytesPerManifest() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let count = 1_000
        for index in 0..<count {
            let shard = try await putShard(store, payload: "sized-\(index)")
            try await putManifest(
                store, sessionID: "s\(index % 8)", seq: UInt64(index + 1), shards: [shard])
        }
        try await saveCache(store, root: root)
        let size = try #require(
            try FileManager.default.attributesOfItem(atPath: cacheURL(root).path)[.size] as? Int)
        #expect(size > HydrangeaGCGraphCacheFile.headerSize + HydrangeaGCGraphCacheFile.trailerSize)
        #expect(size <= 200 * count, "\(size) bytes for \(count) manifests")

        let relaunched = await makeStore(root: root)
        #expect(await relaunched.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let stats = try await passStats(relaunched)
        #expect(stats.cacheSeeded == count)
        #expect(stats.decodedThisPass == 0)
    }

    // MARK: - Never from an aborted pass

    @Test func aPassThatAbortedInTheWarmPhaseDoesNotSave() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        _ = try await buildFixture(store)
        let digest = try await store.headsDigest(project: projectUUID)
        let started = Flag()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            guard decoded == 2, started.claim() else { return }
            _ = await store.prepareEviction(project: project, expectedHeadsDigest: digest)
        }
        let aborted = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(aborted.outcome == .skippedBusy)
        let stats = try await passStats(store)
        #expect(stats.abortedAt == "warm")
        #expect(stats.manifestsDecoded == 2)
        let lines = await store.garbageCollectionGraphCacheSettled()
        #expect(!lines.contains { $0.contains(" saved ") })
        #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path))
        // Nor does a shutdown flush write what that pass left.
        await store.flushGarbageCollectionGraphCaches()
        #expect(!FileManager.default.fileExists(atPath: cacheURL(root).path))
    }

    @Test func aSecondCompletedPassInsideTheIntervalIsHeldForTheShutdownFlush() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        _ = try await buildFixture(store)
        try await saveCache(store, root: root)
        let added = try await putManifest(store, sessionID: "later", seq: 1, shards: [])
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let held = await store.garbageCollectionGraphCacheSettled()
        #expect(held.filter { $0.contains(" saved ") }.count == 1)

        await store.flushGarbageCollectionGraphCaches()
        let flushed = await store.garbageCollectionGraphCacheLines()
        #expect(flushed.filter { $0.contains(" saved ") }.count == 2)
        guard case .loaded(let graph, _) = HydrangeaGCGraphCacheFile.load(
            project: projectUUID, key: key, root: root)
        else {
            Issue.record("the flushed file did not load")
            return
        }
        #expect(graph.presentNode(added.id) != nil)
    }
}
