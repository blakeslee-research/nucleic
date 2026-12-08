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

    // MARK: - Kill switch

    // MARK: - Size

    // MARK: - Never from an aborted pass

}
