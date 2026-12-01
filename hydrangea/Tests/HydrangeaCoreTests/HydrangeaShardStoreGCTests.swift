import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Streaming GC (scout 1026 §4b): the compact manifest graph must change what a pass *holds*,
/// never what it *decides*. The oracle below is the dictionary pass as it stood before the graph,
/// kept verbatim in spirit — decode every manifest into a dictionary, walk it — and every
/// equivalence test runs it and the store's pass against the same files.
@Suite("Hydrangea shard store streaming GC")
struct HydrangeaShardStoreGCTests {
    private let projectUUID = UUID(uuidString: "6A1C2D3E-4F50-6172-8394-A5B6C7D8E9F1")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    // MARK: - Fixture plumbing

    private func makeStore(root: URL) async -> HydrangeaShardStore {
        let held = key
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in held })
        // 1038 Q: record no unchanged mark here, so no later pass in these multi-pass tests is skipped.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-gc-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func setAge(_ url: URL, _ stamp: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
    }

    /// Makes every stamp count as settled at once, so a test about the cache's hits is not at the
    /// mercy of how freshly its fixture was written. The settle rule itself is tested with a
    /// clock of its own, and the in-place rewrite test waits the window out for real.
    private func settleStamps(_ store: HydrangeaShardStore) async {
        let held = key
        await store.setManifestStampTrust(project: projectUUID, key: held) { Int64.max }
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
        _ store: HydrangeaShardStore, stream: HydrangeaStreamKind, sessionID: String?,
        ownerDeviceID: String = "host-A", gen: UInt64 = 1, seq: UInt64,
        parent: String? = nil, shards: [HydrangeaManifest.ShardRef]
    ) async throws -> (id: String, manifest: HydrangeaManifest) {
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream, sessionID: sessionID,
            ownerDeviceID: ownerDeviceID, ownerGeneration: gen, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .gitPack, shards: shards,
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        return (sealed.id, manifest)
    }

    /// Every regular file under the project, relative to it.
    private func projectFiles(_ root: URL) throws -> Set<String> {
        let base = projectDir(root)
        let fm = FileManager.default
        guard fm.fileExists(atPath: base.path) else { return [] }
        var files = Set<String>()
        for sub in try fm.subpathsOfDirectory(atPath: base.path) {
            let path = base.appendingPathComponent(sub).path
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { continue }
            files.insert(sub)
        }
        return files
    }

    // MARK: - Oracle: the dictionary pass

    /// What the pre-graph pass would delete, in orphan mode, with no deletion failures.
    struct OracleResult: Equatable {
        var outcome: HydrangeaGCOutcome
        var blockedManifestID: String?
        var manifests: Set<String> = []
        var shards: Set<String> = []
        var quarantine: Set<String> = []
    }

    private func oracleBlobFiles(_ dir: URL) throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return [] }
        var files: [URL] = []
        for sub in try fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        where sub.lastPathComponent != "quarantine" {
            files += try fm.contentsOfDirectory(
                at: sub, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        }
        return files.filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
            .sorted { $0.path < $1.path }
    }

    private func oracleQuarantineFiles(_ dir: URL) throws -> [URL] {
        let quarantine = dir.appendingPathComponent("quarantine", isDirectory: true)
        guard FileManager.default.fileExists(atPath: quarantine.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: quarantine, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
    }

    private func oracle(
        root: URL, heads: [HydrangeaHead], ledgerRoots: [String],
        policy: HydrangeaRetention, now: Date
    ) throws -> OracleResult {
        let manifestsDir = projectDir(root).appendingPathComponent("manifests")
        let objectsDir = projectDir(root).appendingPathComponent("objects")
        let manifestURLs = try oracleBlobFiles(manifestsDir)
        let shardURLs = try oracleBlobFiles(objectsDir)
        let quarantineURLs = try oracleQuarantineFiles(manifestsDir)
            + oracleQuarantineFiles(objectsDir)

        var manifests: [String: (url: URL, manifest: HydrangeaManifest)] = [:]
        for url in manifestURLs {
            let id = url.lastPathComponent
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == id,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == projectUUID
            else { return OracleResult(outcome: .blockedUnreadableManifest, blockedManifestID: id) }
            manifests[id] = (url, manifest)
        }

        var reachedManifestIDs = Set<String>()
        var reachedShardIDs = Set<String>()
        func mark(roots: [String]) -> String? {
            var pending = roots.sorted(by: >)
            while let id = pending.popLast() {
                guard let entry = manifests[id] else { return id }
                guard reachedManifestIDs.insert(id).inserted else { continue }
                for shard in entry.manifest.shards where !reachedShardIDs.contains(shard.id) {
                    let shardURL = objectsDir.appendingPathComponent(String(shard.id.prefix(2)))
                        .appendingPathComponent(shard.id)
                    guard let values = try? shardURL.resourceValues(
                              forKeys: [.isRegularFileKey, .fileSizeKey]),
                          values.isRegularFile == true,
                          let size = values.fileSize,
                          UInt64(size) == shard.byteCount
                    else { return id }
                    reachedShardIDs.insert(shard.id)
                }
                if let parent = entry.manifest.parentManifest { pending.append(parent) }
            }
            return nil
        }
        if let incomplete = mark(roots: heads.map(\.manifestID)) {
            return OracleResult(outcome: .blockedIncompleteHead, blockedManifestID: incomplete)
        }
        if let incomplete = mark(roots: ledgerRoots) {
            return OracleResult(outcome: .blockedIncompleteRetainedRoot, blockedManifestID: incomplete)
        }

        func aged(_ url: URL, cutoff: Date) -> Bool {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attributes[.modificationDate] as? Date
            else { return false }
            return mtime < cutoff
        }
        let sweepCutoff = now.addingTimeInterval(-policy.sweepMinAge)
        let manifestCandidates = manifestURLs.filter {
            !reachedManifestIDs.contains($0.lastPathComponent) && aged($0, cutoff: sweepCutoff)
        }.map(\.lastPathComponent)
        let candidateIDs = Set(manifestCandidates)
        var protectedShardIDs = reachedShardIDs
        for (id, entry) in manifests where !candidateIDs.contains(id) {
            for shard in entry.manifest.shards { protectedShardIDs.insert(shard.id) }
        }
        let shardCandidates = shardURLs.filter {
            !protectedShardIDs.contains($0.lastPathComponent) && aged($0, cutoff: sweepCutoff)
        }.map(\.lastPathComponent)
        let quarantineCutoff = now.addingTimeInterval(-policy.quarantineMinAge)
        let quarantineCandidates = quarantineURLs.filter { aged($0, cutoff: quarantineCutoff) }
            .map(\.lastPathComponent)
        return OracleResult(
            outcome: .completed, blockedManifestID: nil, manifests: candidateIDs,
            shards: Set(shardCandidates), quarantine: Set(quarantineCandidates))
    }

    private func runOracle(
        _ store: HydrangeaShardStore, root: URL, policy: HydrangeaRetention, now: Date
    ) async throws -> OracleResult {
        let heads = Array(try await store.strictWriterHeads(projectUUID: projectUUID).values)
        let ledger = try await store.readRetentionLedger(project: projectUUID)
        return try oracle(
            root: root, heads: heads, ledgerRoots: ledger?.markedRootManifestIDs ?? [],
            policy: policy, now: now)
    }

    /// Runs the store's pass in orphan mode and reads back what it actually removed.
    private func runStorePass(
        _ store: HydrangeaShardStore, root: URL, policy: HydrangeaRetention, now: Date
    ) async throws -> (OracleResult, HydrangeaGCProjectReport) {
        let before = try projectFiles(root)
        let report = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly, now: now)
        let removed = before.subtracting(try projectFiles(root))
        var result = OracleResult(
            outcome: report.outcome, blockedManifestID: report.blockedReason?.manifestID)
        for path in removed {
            let components = path.split(separator: "/")
            let name = String(components.last!)
            if components.contains("quarantine") {
                result.quarantine.insert(name)
            } else if components.first == "manifests" {
                result.manifests.insert(name)
            } else if components.first == "objects" {
                result.shards.insert(name)
            }
        }
        return (result, report)
    }

    // MARK: - Random fixture stores

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func randomHex(_ rng: inout SplitMix) -> String {
        (0..<4).map { _ in String(format: "%016llx", rng.next()) }.joined()
    }

    /// Chains of history and worktree manifests over a shared shard pool: some headed, some
    /// orphaned, some with a parent nobody holds, some files young, a few quarantined blobs and
    /// unreferenced shards. `breakHeadClosure` removes a shard a headed chain needs.
    private func buildRandomStore(
        _ store: HydrangeaShardStore, root: URL, seed: UInt64, round: Int,
        breakHeadClosure: Bool = false
    ) async throws {
        var rng = SplitMix(state: seed &* 31 &+ UInt64(round))
        let old = Date().addingTimeInterval(-7200)
        var pool: [HydrangeaManifest.ShardRef] = []
        for index in 0..<24 {
            pool.append(try await putShard(store, payload: "seed-\(seed)-r\(round)-shard-\(index)"))
        }
        var headedShards: [HydrangeaManifest.ShardRef] = []
        for chain in 0..<10 {
            let stream: HydrangeaStreamKind = Bool.random(using: &rng) ? .history : .worktreeSnapshot
            let headed = stream == .history && Int.random(in: 0..<10, using: &rng) < 6
            var parent: String? = (!headed && Int.random(in: 0..<10, using: &rng) < 2)
                ? randomHex(&rng) : nil
            var tip: (id: String, manifest: HydrangeaManifest)?
            for seq in 1...UInt64(Int.random(in: 1...4, using: &rng)) {
                let shards = (0..<Int.random(in: 0...4, using: &rng)).map { _ in
                    pool[Int.random(in: 0..<pool.count, using: &rng)]
                }
                let put = try await putManifest(
                    store, stream: stream, sessionID: "s\(seed)-r\(round)-c\(chain)", seq: seq,
                    parent: parent, shards: shards)
                if headed { headedShards += shards }
                parent = put.id
                tip = put
            }
            if headed, let tip {
                try await store.advanceHead(tip.manifest.head(manifestID: tip.id))
            }
        }
        // Unreferenced shards and quarantined blobs.
        for index in 0..<3 {
            _ = try await putShard(store, payload: "seed-\(seed)-r\(round)-loose-\(index)")
        }
        for kind in ["manifests", "objects"] {
            let quarantine = projectDir(root).appendingPathComponent(kind)
                .appendingPathComponent("quarantine", isDirectory: true)
            try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
            let file = quarantine.appendingPathComponent("q-\(seed)-\(round)-\(kind)")
            try Data("quarantined".utf8).write(to: file)
        }
        // Ages: everything this round old, then a random third young again.
        let created = try projectFiles(root)
        for path in created.sorted() {
            let url = projectDir(root).appendingPathComponent(path)
            guard !path.hasSuffix(".json") else { continue }
            try setAge(url, Int.random(in: 0..<3, using: &rng) == 0 ? Date() : old)
        }
        if breakHeadClosure, let victim = headedShards.first {
            try? FileManager.default.removeItem(
                at: blobURL(root: root, kind: "objects", id: victim.id))
        }
    }

    // MARK: - Equivalence

    @Test(arguments: [UInt64(1), 2, 3, 4, 5, 6, 7, 8])
    func graphPassDeletesExactlyWhatTheDictionaryPassWouldAcrossRounds(seed: UInt64) async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        let policy = HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600)
        // Round 0 builds the cache from nothing; rounds 1 and 2 add content to a warm cache, and
        // round 2 adopts a retention ledger so its legacy roots join the mark.
        for round in 0..<3 {
            try await buildRandomStore(store, root: root, seed: seed, round: round)
            if round == 2 { _ = try await store.ensureRetentionLedger(project: projectUUID) }
            let now = Date()
            let expected = try await runOracle(store, root: root, policy: policy, now: now)
            let reportOnly = await store.collectGarbage(
                project: projectUUID, policy: policy, mode: .reportOnly, now: now)
            if expected.outcome == .completed {
                #expect(reportOnly.outcome == .reportOnly)
                #expect(reportOnly.manifestFilesEligible == expected.manifests.count)
                #expect(reportOnly.shardFilesEligible == expected.shards.count)
                #expect(reportOnly.quarantineFilesEligible == expected.quarantine.count)
            } else {
                #expect(reportOnly.outcome == expected.outcome)
            }
            let (actual, _) = try await runStorePass(store, root: root, policy: policy, now: now)
            #expect(actual == expected, "seed \(seed) round \(round)")
        }
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.manifests > 0)
        // The orphan pass right after the report pass had every manifest cached already.
        #expect(stats.manifestsDecoded == 0)
    }

    @Test(arguments: [UInt64(11), 12, 13])
    func aBrokenHeadClosureBlocksIdentically(seed: UInt64) async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let policy = HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600)
        try await buildRandomStore(store, root: root, seed: seed, round: 0, breakHeadClosure: true)
        let now = Date()
        let expected = try await runOracle(store, root: root, policy: policy, now: now)
        let (actual, _) = try await runStorePass(store, root: root, policy: policy, now: now)
        #expect(actual == expected)
    }

    @Test func adoptionOverTheGraphPinsTheSameLegacyRootsAsTheDictionaryAudit() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let shard = try await putShard(store, payload: "adoption")
        // Two severed worktree segments (one of two manifests), one headed history chain.
        let first = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "wt-1", seq: 1, shards: [shard])
        let second = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "wt-1", seq: 2, parent: first.id,
            shards: [shard])
        let lone = try await putManifest(
            store, stream: .worktreeSnapshot, sessionID: "wt-2", ownerDeviceID: "host-B",
            gen: 3, seq: 7, shards: [])
        let history = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 1, shards: [shard])
        try await store.advanceHead(history.manifest.head(manifestID: history.id))
        // Warm the cache with a GC pass first, so adoption reads it rather than decoding.
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        let ledger = try await store.ensureRetentionLedger(project: projectUUID)
        let preserved = ledger.streams.flatMap { stream in
            stream.ledger.filter { $0.state == .legacyPreserved }.map { record in
                "\(stream.key.sessionID ?? "-")/\(stream.writerDeviceID ?? "-")/"
                    + "\(record.root.manifestID)/\(record.root.ownerGeneration)/"
                    + "\(record.root.snapshotSeq)"
            }
        }
        #expect(Set(preserved) == [
            "wt-1/-/\(second.id)/1/2",
            "wt-2/-/\(lone.id)/3/7",
        ])
        _ = first
    }

    // MARK: - Cache invalidation

    @Test func aManifestReplacedInPlaceIsDecodedAgain() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let shard = try await putShard(store, payload: "replaced in place")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", seq: 1, shards: [shard])
        let other = try await putManifest(
            store, stream: .history, sessionID: "other", seq: 1, shards: [shard])
        // A stamp vouches only once its ctime is a full settle window (2 s) older than the moment
        // it was observed, because a filesystem's ctime can be that coarse (FAT, exFAT). Wait the
        // window out for real, so the stamps below are genuinely settled whatever this
        // filesystem's granularity.
        try await Task.sleep(for: .milliseconds(2_100))
        // This test is about the manifest cache's per-file stamps. The unchanged-since-last-pass
        // skip (1038 Q) is keyed on the fan-out directories, which an in-place rewrite does not
        // touch (the store only ever writes a manifest by rename), so it would answer the
        // rewritten passes below without reading the cache at all; keep it from recording a mark.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.manifestsDecoded == 2)
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.manifestsDecoded == 0)

        // Same id, same bytes rewritten: the ctime moved (a settle window past the recorded one), so it
        // is verified again — and passes.
        let url = blobURL(root: root, kind: "manifests", id: manifestID)
        let original = try Data(contentsOf: url)
        let originalDate = try #require(
            try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try original.write(to: url)
        try setAge(url, originalDate)
        let rewritten = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(rewritten.outcome == .reportOnly)
        // Read once, by the synchronous tail (1040). An in-place rewrite leaves the fan-out
        // directory's stamp alone, so the warm phase skips the fan-out it walked on the pass above;
        // the tail verifies every listed manifest by its own stamp and decodes the rewrite. (Before
        // 1040 the warm phase re-listed every fan-out and read it too, for 2.)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.manifestsDecoded == 1)

        // Same id, different bytes of the same length, mtime restored, rewritten in place several
        // times in a row — on a coarse-ctime filesystem every one of them shares the previous
        // rewrite's ctime. The previous rewrite was younger than the settle window, so the cache
        // holds no stamp for it and the pass reads the file again whatever the ctimes say,
        // refusing exactly as the dictionary pass would.
        var corrupted = original
        corrupted[corrupted.count - 1] ^= 0xFF
        for _ in 0..<6 {
            try corrupted.write(to: url)
            try setAge(url, originalDate)
        }
        let report = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason == .init(code: .unreadableManifest, manifestID: manifestID))
        #expect(report.manifestFilesRemoved == 0)
        #expect(report.shardFilesRemoved == 0)
        #expect(FileManager.default.fileExists(
            atPath: blobURL(root: root, kind: "manifests", id: other.id).path))
        // A forgotten entry is never vouched for again.
        let graph = try #require(await store.cachedManifestGraph(project: projectUUID))
        #expect(graph.presentNode(manifestID) == nil)
        #expect(graph.presentNode(other.id) != nil)
    }

    @Test func aStampVouchesOnlyOnceItsCtimeIsAFullSettleWindowOlderThanTheObservation() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "fresh", seq: 1, shards: [])
        let url = blobURL(root: root, kind: "manifests", id: manifestID)
        let stamp = try #require(HydrangeaManifestFileStamp(path: url.path))
        let ctime = stamp.changedNs
        let window = HydrangeaManifestStampTrust.defaultSettleNs
        #expect(window == 2_000_000_000)

        // The rule itself, at its edges. A ctime in the observation's future never settles.
        let trust = HydrangeaManifestStampTrust()
        #expect(trust.isSettled(stamp, observedAtNs: ctime + window))
        #expect(!trust.isSettled(stamp, observedAtNs: ctime + window - 1))
        #expect(!trust.isSettled(stamp, observedAtNs: ctime - 1))

        let held = key
        let project = projectUUID
        // The stamp trust runs on the fake clock below; the unchanged-since-last-pass skip (1038 Q)
        // runs on the wall clock, and on a loaded runner the real time between the write and the
        // first pass can pass its 2 s settle window and turn the later passes into skips.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        // Observed half a window after the write: nothing is recorded, so every pass reads the
        // file again (the warm phase and the synchronous phase each read it, nothing is cached).
        await store.setManifestStampTrust(project: project, key: held) { ctime + window / 2 }
        _ = await store.collectGarbage(project: project, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: project)?.manifestsDecoded == 2)
        _ = await store.collectGarbage(project: project, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: project)?.manifestsDecoded == 2)

        // A full window later the same file is read once more, recorded, and vouched for.
        await store.setManifestStampTrust(project: project, key: held) { ctime + window }
        _ = await store.collectGarbage(project: project, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: project)?.manifestsDecoded == 1)
        _ = await store.collectGarbage(project: project, mode: .reportOnly)
        #expect(await store.garbageCollectionPassStats(project: project)?.manifestsDecoded == 0)
    }

    @Test func aFreshlyRewrittenManifestIsReadAgainWhateverTheFilesystemsCtimeGranularity() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "coarse", seq: 1, shards: [])
        let url = blobURL(root: root, kind: "manifests", id: manifestID)
        let original = try Data(contentsOf: url)
        let originalDate = try #require(
            try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        // The observation is real time, so the fixture's just-written file has not settled: the
        // cache records no stamp for it, and a rewrite in the same ctime tick cannot be vouched for.
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        var corrupted = original
        corrupted[corrupted.count - 1] ^= 0xFF
        try corrupted.write(to: url)
        try setAge(url, originalDate)
        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason?.manifestID == manifestID)
    }

    // MARK: - Full mode's snapshot re-check

    private final class WallClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date { lock.withLock { date } }
        func set(_ value: Date) { lock.withLock { date = value } }
    }

    private func fullPolicy(snapshotAt: Date) -> HydrangeaGCFullModePolicy {
        let devices = ["host-A"]
        return HydrangeaGCFullModePolicy(
            fleetSnapshotAt: snapshotAt,
            rosterDigest: HydrangeaGCFullModePolicy.rosterDigest(for: devices),
            applicableDeviceIDs: devices, localDeviceID: "host-A", projectLifecycle: .active)
    }

    @Test func aFullPassWhoseFleetSnapshotAgesOutDuringTheWarmPhaseDeletesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        for index in 0..<4 {
            let shard = try await putShard(store, payload: "aging-\(index)")
            try await putManifest(
                store, stream: .history, sessionID: "orphan-\(index)", seq: 1, shards: [shard])
        }
        let old = Date().addingTimeInterval(-7200)
        for path in try projectFiles(root) where !path.hasSuffix(".json") {
            try setAge(projectDir(root).appendingPathComponent(path), old)
        }
        let before = try projectFiles(root)
        let policy = HydrangeaRetention(sweepMinAge: 3600)
        let start = Date()
        let clock = WallClock(start)
        await store.setGarbageCollectionClock { clock.now }
        let fullPolicy = fullPolicy(snapshotAt: start.addingTimeInterval(-60))

        // The admission gate sees a one-minute-old snapshot; the warm phase then takes a
        // simulated twenty minutes, so the synchronous phase must see it expired.
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in
            clock.set(start.addingTimeInterval(20 * 60))
        }
        let refused = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .full, now: start,
            fullModePolicy: fullPolicy)
        #expect(refused.outcome == .blockedRetentionMetadata)
        #expect(refused.blockedReason?.code == .retentionFleetSnapshotStale)
        #expect(refused.fullMode?.status == .blockedFleetCapability)
        #expect(refused.manifestFilesRemoved == 0 && refused.shardFilesRemoved == 0)
        #expect(try projectFiles(root) == before)

        // Control: the same pass with a clock that holds is not refused as stale.
        clock.set(start)
        await store.setGarbageCollectionWarmHook(nil)
        let admitted = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .full, now: start,
            fullModePolicy: fullPolicy)
        #expect(admitted.outcome != .blockedRetentionMetadata)
    }

    // MARK: - Eviction and pressure relief

    @Test func aCommittedEvictionDropsTheProjectsCachedGraphAndACancelledOneKeepsIt() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let shard = try await putShard(store, payload: "evicted")
        let history = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 1, shards: [shard])
        try await store.advanceHead(history.manifest.head(manifestID: history.id))
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(await store.cachedManifestGraph(project: projectUUID) != nil)

        func prepare() async throws -> HydrangeaPreparedProjectEviction {
            let digest = try await store.headsDigest(project: projectUUID)
            guard case .prepared(let prepared) = await store.prepareEviction(
                project: projectUUID, expectedHeadsDigest: digest)
            else {
                Issue.record("eviction was not prepared")
                throw CancellationError()
            }
            return prepared
        }
        try await store.cancelEviction(try await prepare())
        #expect(await store.cachedManifestGraph(project: projectUUID) != nil)

        _ = try await store.commitEviction(try await prepare())
        #expect(await store.cachedManifestGraph(project: projectUUID) == nil)
    }

    private final class Reliefs: @unchecked Sendable {
        private let lock = NSLock()
        private var reasons: [String] = []
        var seen: [String] { lock.withLock { reasons } }
        func record(_ reason: String) { lock.withLock { reasons.append(reason) } }
    }

    @Test func thePressureReliefRunsOffTheActorAfterAnyPassThatListedOrDecoded() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await putManifest(
            await makeStore(root: root), stream: .history, sessionID: "o", seq: 1, shards: [])

        // A pass that stops at the missing key allocated nothing worth handing back.
        let keyless = HydrangeaShardStore(root: root, keyProvider: { _ in nil })
        await keyless.setGarbageCollectionUnchangedSettle(seconds: .infinity)  // 1038 Q: no mark.
        let skipped = Reliefs()
        await keyless.setGarbageCollectionPressureRelief { skipped.record($0) }
        let missing = await keyless.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(missing.outcome == .skippedKeyMissing)
        try await Task.sleep(for: .milliseconds(200))
        #expect(skipped.seen.isEmpty)

        let store = await makeStore(root: root)
        let completed = Reliefs()
        await store.setGarbageCollectionPressureRelief { completed.record($0) }
        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(report.outcome == .reportOnly)
        // Detached: it lands some time after the pass returned.
        for _ in 0..<200 where completed.seen.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completed.seen == ["gc project=\(projectUUID.uuidString.prefix(8))"])
    }

    @Test func aManifestDeletedBehindTheStoreLeavesTheGraph() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let shard = try await putShard(store, payload: "deleted behind")
        let parent = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 1, shards: [shard])
        let child = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 2, parent: parent.id, shards: [])
        try await store.advanceHead(child.manifest.head(manifestID: child.id))
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)

        try FileManager.default.removeItem(at: blobURL(root: root, kind: "manifests", id: parent.id))
        let report = await store.collectGarbage(project: projectUUID, mode: .orphanOnly)
        // The cached parent must not complete the head's closure.
        #expect(report.outcome == .blockedIncompleteHead)
        #expect(report.blockedReason == .init(code: .incompleteHead, manifestID: parent.id))
    }

    @Test func aChangedProjectKeyEmptiesTheGraph() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        final class KeyBox: @unchecked Sendable {
            let lock = NSLock()
            var key: HydrangeaCrypto.ProjectKey
            init(_ key: HydrangeaCrypto.ProjectKey) { self.key = key }
        }
        let box = KeyBox(key)
        let store = HydrangeaShardStore(
            root: root, keyProvider: { _ in box.lock.withLock { box.key } })
        // 1038 Q: record no unchanged mark, so the second pass below is never turned into a skip.
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        let shard = try await putShard(store, payload: "rekeyed")
        let (manifestID, _) = try await putManifest(
            store, stream: .history, sessionID: "orphan", seq: 1, shards: [shard])
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        box.lock.withLock {
            box.key = try! HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x5A, count: 32))
        }
        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason?.manifestID == manifestID)
    }

    // MARK: - Yield, abort, reschedule

    private actor Latch {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        /// True exactly once.
        func claim() -> Bool { lock.withLock { defer { value = true }; return !value } }
    }

    @Test func aLeaseTakenMidWarmLetsTheWarmPhaseFinishAndTheRetryDecodesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        let policy = HydrangeaRetention(sweepMinAge: 3600)
        var orphanShards: [HydrangeaManifest.ShardRef] = []
        for index in 0..<12 {
            let shard = try await putShard(store, payload: "busy-\(index)")
            orphanShards.append(shard)
            try await putManifest(
                store, stream: .history, sessionID: "orphan-\(index)", seq: 1, shards: [shard])
        }
        let old = Date().addingTimeInterval(-7200)
        for path in try projectFiles(root) where !path.hasSuffix(".json") {
            try setAge(projectDir(root).appendingPathComponent(path), old)
        }
        let before = try projectFiles(root)

        let leaseHeld = Latch()
        let release = Latch()
        let started = Flag()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            guard decoded == 4, started.claim() else { return }
            Task {
                await store.withProjectActivity(project: project) {
                    await leaseHeld.open()
                    await release.wait()
                }
            }
            await leaseHeld.wait()
        }
        // The lease opens a third of the way through the warm phase, which reads on to the end and
        // only then, where the pass stops suspending, finds the project busy.
        let skipped = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly)
        #expect(skipped.outcome == .skippedBusy)
        #expect(skipped.manifestFilesRemoved == 0 && skipped.shardFilesRemoved == 0)
        #expect(try projectFiles(root) == before)
        let skippedStats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(!skippedStats.abortedBusy)
        #expect(skippedStats.busy == .activityLease)
        #expect(skippedStats.manifests == 12)
        #expect(skippedStats.manifestsDecoded == 12)
        // The skip keeps everything the warm phase recorded.
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == 12)

        // Still leased: the producer's retry warms from the cache alone and is skipped again.
        #expect(await store.collectGarbage(project: projectUUID, policy: policy, mode: .orphanOnly)
            .outcome == .skippedBusy)
        #expect(await store.garbageCollectionPassStats(project: projectUUID)?.manifestsDecoded == 0)

        await release.open()
        await store.setGarbageCollectionWarmHook(nil)
        // Wait for the lease to drain, then retry: the pass finishes without decoding anything,
        // and deletes what the dictionary pass would.
        var retried: HydrangeaGCProjectReport?
        for _ in 0..<200 {
            let now = Date()
            let expected = try await runOracle(store, root: root, policy: policy, now: now)
            let (actual, report) = try await runStorePass(store, root: root, policy: policy, now: now)
            if report.outcome == .skippedBusy {
                try await Task.sleep(nanoseconds: 5_000_000)
                continue
            }
            #expect(actual == expected)
            retried = report
            break
        }
        let report = try #require(retried)
        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved == 12)
        #expect(report.shardFilesRemoved == 12)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(!stats.abortedBusy)
        #expect(stats.busy == nil)
        #expect(stats.manifestsDecoded == 0)
        #expect(stats.bytesFreed == report.manifestBytesRemoved + report.shardBytesRemoved)
    }

    @Test func aSecondPassOverTheSameProjectWhileOneIsWarmingIsSkippedBusy() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        for index in 0..<3 {
            try await putManifest(
                store, stream: .history, sessionID: "o-\(index)", seq: 1, shards: [])
        }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var outcome: HydrangeaGCOutcome?
        }
        let nested = Box()
        let started = Flag()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in
            guard started.claim() else { return }
            let outcome = await store.collectGarbage(project: project, mode: .reportOnly).outcome
            nested.lock.withLock { nested.outcome = outcome }
        }
        let outer = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(outer.outcome == .reportOnly)
        #expect(nested.lock.withLock { nested.outcome } == .skippedBusy)
    }

    @Test func thePassIsRegisteredAsAnActiveTaskWhileItRuns() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        try await putManifest(store, stream: .history, sessionID: "o", seq: 1, shards: [])
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var names: [String] = []
        }
        let seen = Box()
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in
            let names = HydrangeaActiveTasks.shared.names
            seen.lock.withLock { seen.names = names }
        }
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        let label = "gc project=\(projectUUID.uuidString.prefix(8))"
        // (Not asserted cleared afterwards: sibling tests run passes under the same label.)
        #expect(seen.lock.withLock { seen.names }.contains(label))
    }

    // MARK: - The graph itself

    @Test func graphKeepsExoticIdsVerbatimAndPacksHexIds() {
        var graph = HydrangeaManifestGraph(key: key)
        let hexShard = String(repeating: "0123456789abcdef", count: 4)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .worktreeSnapshot, sessionID: "s",
            ownerDeviceID: "dev", ownerGeneration: 2, snapshotSeq: 9,
            parentManifest: "not-a-hex-parent", payloadKind: .gitPack,
            shards: [
                .init(id: hexShard, byteCount: 10), .init(id: "WEIRD", byteCount: 3),
                .init(id: hexShard, byteCount: 11),
            ],
            createdAtMs: 1)
        let id = String(repeating: "f", count: 64)
        graph.record(id: id, manifest: manifest, stamp: nil)
        let node = try! #require(graph.presentNode(id))
        #expect(graph.idString(node) == id)
        #expect(graph.parentID(node) == "not-a-hex-parent")
        #expect(graph.presentNode("not-a-hex-parent") == nil)
        #expect(graph.ownerDeviceID(node) == "dev")
        #expect(graph.sessionID(node) == "s")
        #expect(graph.nodes[Int(node)].ownerGeneration == 2)
        #expect(graph.nodes[Int(node)].snapshotSeq == 9)
        let refs = graph.refRange(node).map { graph.shardRefs[Int(graph.refs[$0])] }
        #expect(refs.map { graph.shardIDString($0.shard) } == [hexShard, "WEIRD", hexShard])
        #expect(refs.map(\.byteCount) == [10, 3, 11])
        // Two declared sizes, one shard.
        #expect(graph.shardCount == 2)
        #expect(graph.shardOrdinal("WEIRD") != nil)
        #expect(graph.shardOrdinal(String(repeating: "0", count: 64)) == nil)
        #expect(HydrangeaGraphID.canonical(hexShard.uppercased()) == nil)
        #expect(HydrangeaGraphID.canonical(hexShard)?.hex == hexShard)
    }

    @Test func graphCostsAboutFourBytesPerShardReference() {
        var graph = HydrangeaManifestGraph(key: key)
        var rng = SplitMix(state: 99)
        let pool = (0..<512).map { _ in randomHex(&rng) }
        var parent: String?
        for index in 0..<2000 {
            let manifest = HydrangeaManifest(
                project: .init(uuid: projectUUID), stream: .history, sessionID: "s\(index % 40)",
                ownerDeviceID: "dev", ownerGeneration: 1, snapshotSeq: UInt64(index + 1),
                parentManifest: parent, payloadKind: .gitPack,
                shards: (0..<100).map { _ in
                    .init(id: pool[Int.random(in: 0..<pool.count, using: &rng)], byteCount: 4096)
                },
                createdAtMs: 1)
            let id = randomHex(&rng)
            graph.record(id: id, manifest: manifest, stamp: nil)
            parent = id
        }
        #expect(graph.liveRefCount == 200_000)
        #expect(graph.shardCount <= 512)
        #expect(graph.refs.count == graph.liveRefCount)
        let bytesPerRef = Double(graph.approximateBytes) / Double(graph.liveRefCount)
        // A reference is one UInt32. Array growth slack (up to 2x) and the ~160 B of node and
        // index per manifest amortize to a few bytes more at 100 references a manifest. The
        // dictionary pass held ~120 B per reference.
        #expect(bytesPerRef < 10, "\(bytesPerRef) B per reference")
    }

    @Test func compactionReclaimsForgottenManifestsAndKeepsLookups() {
        var graph = HydrangeaManifestGraph(key: key)
        var rng = SplitMix(state: 7)
        var ids: [String] = []
        var parent: String?
        for index in 0..<200 {
            let manifest = HydrangeaManifest(
                project: .init(uuid: projectUUID), stream: .history, sessionID: nil,
                ownerDeviceID: "dev-\(index % 3)", ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1), parentManifest: parent, payloadKind: .gitPack,
                shards: (0..<50).map { _ in .init(id: randomHex(&rng), byteCount: 1) },
                createdAtMs: 1)
            let id = randomHex(&rng)
            graph.record(id: id, manifest: manifest, stamp: nil)
            ids.append(id)
            parent = id
        }
        for id in ids.prefix(150) { graph.forget(graph.presentNode(id)!) }
        #expect(graph.deadRefs == 150 * 50)
        graph.compactIfWasteful()
        #expect(graph.deadRefs == 0)
        #expect(graph.refs.count == 50 * 50)
        #expect(graph.shardCount == 50 * 50)
        #expect(graph.presentCount == 50)
        for (offset, id) in ids.enumerated().dropFirst(150) {
            let node = try! #require(graph.presentNode(id))
            #expect(graph.refRange(node).count == 50)
            #expect(graph.parentID(node) == ids[offset - 1])
            #expect(graph.ownerDeviceID(node) == "dev-\(offset % 3)")
        }
        // The oldest survivor's parent was forgotten: a placeholder, never present.
        let oldest = graph.presentNode(ids[150])!
        #expect(graph.parentNode(oldest).map { graph.nodes[Int($0)].present } == false)
    }

    @Test func passLineNamesTheFigures() {
        var stats = HydrangeaGCPassStats(projectUUID: projectUUID, outcome: .completed)
        stats.manifests = 50_000
        stats.manifestsDecoded = 12
        stats.shards = 4096
        stats.shardRefs = 1_200_000
        stats.graphBytes = 9_000_000
        stats.bytesFreed = 123
        stats.peakFootprintDeltaBytes = 4_000_000
        stats.elapsedSeconds = 1.2345
        #expect(stats.line == "gc pass: project=6A1C2D3E outcome=completed manifests=50000 "
            + "decoded=12 shards=4096 refs=1200000 graphBytes=9000000 bytesFreed=123 "
            + "peakFootprintDeltaBytes=4000000 elapsedMs=1235 warmMs=0 tailWaitMs=0 resumed=false "
            + "decodedThisPass=12 peakPhase=entry graphNodes=0 cacheSeeded=0"
            + " seedDeltaBytes=0 graphBytesAtPeak=0 tailMs=0 tailFanouts=0/0 tailStatMs=0"
            + " tailListMs=0 tailSweepMs=0 tailMarkMs=0 tailDecodeMs=0")
        stats.peakPhase = "tail"
        stats.graphNodes = 50_000
        #expect(stats.line.contains(" decodedThisPass=12 peakPhase=tail graphNodes=50000 cacheSeeded=0 "))
        stats.abortedBusy = true
        stats.outcome = .skippedBusy
        stats.peakFootprintDeltaBytes = nil
        #expect(stats.line.hasPrefix("gc pass: project=6A1C2D3E outcome=skippedBusy abortedBusy=true "))
        #expect(stats.line.contains("peakFootprintDeltaBytes=n/a"))
    }

    @Test func peakFootprintDeltaIsTheHighestSampleOverTheStart() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        for index in 0..<3 {
            try await putManifest(store, stream: .history, sessionID: "o-\(index)", seq: 1, shards: [])
        }
        final class Samples: @unchecked Sendable {
            let lock = NSLock()
            var values: [UInt64] = [1_000, 5_000, 3_000]
            func next() -> UInt64 { lock.withLock { values.count > 1 ? values.removeFirst() : values[0] } }
        }
        let samples = Samples()
        await store.setGarbageCollectionFootprintReader { samples.next() }
        _ = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.peakFootprintDeltaBytes == 4_000)
        // A pass that seeded nothing reports no seed and read the footprint no extra time (1043).
        #expect(stats.seedDeltaBytes == 0)
    }

    // MARK: - The age check reads one lstat (1043)

    /// The age check's one `lstat` answers what `attributesOfItem` answered — mtime, size, inode —
    /// for a regular file, a directory, a symlink (answered for itself, not its target) and a
    /// dangling symlink, and fails where the attribute read threw: for a missing path.
    @Test func lstatFactsAnswerWhatTheAttributeReadAnswered() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("regular")
        try Data("0123456789".utf8).write(to: file)
        try setAge(file, Date(timeIntervalSince1970: 1_700_000_123.456))
        let directory = root.appendingPathComponent("directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.path)
        let dangling = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(
            atPath: dangling.path, withDestinationPath: root.appendingPathComponent("gone").path)
        let missing = root.appendingPathComponent("missing")

        for url in [file, directory, link, dangling] {
            let reference = try FileManager.default.attributesOfItem(atPath: url.path)
            let facts = try #require(HydrangeaGCWarmState.lstatFacts(atPath: url.path))
            let referenceDate = try #require(reference[.modificationDate] as? Date)
            #expect(abs(facts.modified.timeIntervalSince(referenceDate)) < 1e-6, "\(url.lastPathComponent)")
            #expect(facts.size == (reference[.size] as? NSNumber)?.uint64Value, "\(url.lastPathComponent)")
            #expect(
                facts.inode == (reference[.systemFileNumber] as? NSNumber)?.uint64Value,
                "\(url.lastPathComponent)")
        }
        let regular = try #require(HydrangeaGCWarmState.lstatFacts(atPath: file.path))
        #expect(regular.size == 10)
        #expect(abs(regular.modified.timeIntervalSince1970 - 1_700_000_123.456) < 1e-3)
        // Never followed: the link is its own entry, as long as the path it holds.
        let linkFacts = try #require(HydrangeaGCWarmState.lstatFacts(atPath: link.path))
        #expect(linkFacts.size == UInt64(file.path.utf8.count))
        #expect(linkFacts.inode != regular.inode)
        #expect(HydrangeaGCWarmState.lstatFacts(atPath: dangling.path) != nil)
        #expect(HydrangeaGCWarmState.lstatFacts(atPath: missing.path) == nil)
        #expect((try? FileManager.default.attributesOfItem(atPath: missing.path)) == nil)
    }

    /// The streamed tail's age check decides exactly what the attribute read decided: the same
    /// candidates and the same bytes for loose shards, a symlink and a dangling symlink; and none
    /// of them under an age floor nothing has reached.
    @Test func theAgeCheckSeesTheSameCandidatesAndBytesAsTheAttributeReadDid() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        var loose: [String] = []
        for index in 0..<3 {
            loose.append(try await putShard(store, payload: "age-loose-\(index)").id)
        }
        let objects = projectDir(root).appendingPathComponent("objects", isDirectory: true)
        let fanout = objects.appendingPathComponent(String(loose[0].prefix(2)), isDirectory: true)
        try FileManager.default.createSymbolicLink(
            atPath: fanout.appendingPathComponent("zz-link").path,
            withDestinationPath: fanout.appendingPathComponent(loose[0]).path)
        try FileManager.default.createSymbolicLink(
            atPath: fanout.appendingPathComponent("zz-dangling").path,
            withDestinationPath: "/nonexistent/hydrangea-gc-age-target")
        // The reference: every entry of the objects fan-outs, read with the call it replaced.
        var expectedCount = 0
        var expectedBytes: UInt64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: objects.path)
        where name != "quarantine" && !name.hasPrefix(".") {
            let directory = objects.appendingPathComponent(name, isDirectory: true)
            for entry in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where !entry.hasPrefix(".") {
                let attributes = try FileManager.default.attributesOfItem(
                    atPath: directory.appendingPathComponent(entry).path)
                expectedCount += 1
                expectedBytes += (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
        #expect(expectedCount == 5)

        let eligible = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 0, quarantineMinAge: 0),
            mode: .reportOnly, now: Date().addingTimeInterval(120))
        #expect(eligible.outcome == .reportOnly)
        #expect(eligible.shardFilesEligible == expectedCount)
        #expect(eligible.shardBytesEligible == expectedBytes)

        let young = await store.collectGarbage(
            project: projectUUID, policy: HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600),
            mode: .reportOnly, now: Date())
        #expect(young.outcome == .reportOnly)
        #expect(young.shardFilesEligible == 0)
    }

    // MARK: - Memory budget

    /// Samples the process footprint from a thread of its own while a synchronous body runs on
    /// the caller's. Darwin only; nowhere else is there a footprint to read.
    private final class FootprintSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var highest: UInt64
        private let finished = DispatchSemaphore(value: 0)

        init(baseline: UInt64) { highest = baseline }

        func start() {
            Thread.detachNewThread { [self] in
                while !lock.withLock({ stopped }) {
                    if let now = HydrangeaProcessMemory.current()?.physFootprintBytes {
                        lock.withLock { highest = max(highest, now) }
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                finished.signal()
            }
        }

        func stop() -> UInt64 {
            lock.withLock { stopped = true }
            finished.wait()
            return lock.withLock { highest }
        }
    }

    private static func currentFootprint() -> UInt64? {
        HydrangeaProcessMemory.current()?.physFootprintBytes
    }

    /// The highest footprint over its starting one while `body` runs; nil where it cannot be read.
    private func peakFootprintDelta(of body: () throws -> Void) rethrows -> UInt64? {
        guard let baseline = Self.currentFootprint() else { try body(); return nil }
        let sampler = FootprintSampler(baseline: baseline)
        sampler.start()
        do { try body() } catch { _ = sampler.stop(); throw error }
        let peak = sampler.stop()
        return peak > baseline ? peak - baseline : 0
    }

    /// 50,000 manifests of 24 references each (1.2 M references): the dictionary pass held
    /// ~120 B a reference, about 145 MB plus the decoded manifests themselves. The graph is
    /// ~4 B a reference. The footprint budget is asserted where the footprint can be read, as a
    /// comparison with the dictionary pass on the same store (the oracle) rather than a figure
    /// that depends on how much heap the allocator happens to be holding.
    @Test func fiftyThousandManifestStoreStaysWithinTheMemoryBudget() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        // Relief is called here, between the measurements, not by the pass on its own thread.
        await store.setGarbageCollectionPressureRelief { _ in }
        let manifestsDir = projectDir(root).appendingPathComponent("manifests", isDirectory: true)
        for byte in 0..<256 {
            try FileManager.default.createDirectory(
                at: manifestsDir.appendingPathComponent(String(format: "%02x", byte)),
                withIntermediateDirectories: true)
        }
        var rng = SplitMix(state: 50_000)
        let pool = (0..<4096).map { _ in randomHex(&rng) }
        let count = 50_000
        let referencesPerManifest = 24
        var parent: String?
        for index in 0..<count {
            let manifest = HydrangeaManifest(
                project: .init(uuid: projectUUID), stream: .history,
                sessionID: "s\(index % 500)", ownerDeviceID: "host-A", ownerGeneration: 1,
                snapshotSeq: UInt64(index / 500 + 1),
                parentManifest: index % 500 == 0 ? nil : parent, payloadKind: .gitPack,
                shards: (0..<referencesPerManifest).map { _ in
                    .init(id: pool[Int.random(in: 0..<pool.count, using: &rng)], byteCount: 65_536)
                },
                createdAtMs: UInt64(index))
            let sealed = try manifest.sealed(with: crypto)
            try sealed.ciphertext.write(
                to: manifestsDir.appendingPathComponent(String(sealed.id.prefix(2)))
                    .appendingPathComponent(sealed.id))
            parent = sealed.id
        }
        // Hand the fixture's freed heap back first, so the pass's own growth is what is measured.
        HydrangeaMallocPressureRelief.run(reason: "gc-budget-test fixture")
        let beforePass = Self.currentFootprint()

        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(report.outcome == .reportOnly)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.manifests == count)
        // The warm phase decoded every manifest; the synchronous phase only stat'ed them.
        #expect(stats.manifestsDecoded == count)
        #expect(stats.shardRefs == count * referencesPerManifest)
        #expect(stats.shards <= pool.count)
        // The tables are trimmed to their content: ~4 B a reference plus ~160 B a manifest (node,
        // owner and session indices, the id index) is the formula (printed below). The measured
        // figure differs by platform with array and dictionary capacity rounding (Linux 13.9 MB,
        // Darwin 19.5 MB against a 12.8 MB formula), so the bound is a flat 24 MiB. The
        // dictionary pass's references alone were ~145 MB.
        let expectedGraphBytes = count * referencesPerManifest * 4 + count * 160
        #expect(stats.graphBytes < 24 * 1024 * 1024,
                "graph \(stats.graphBytes) B (formula \(expectedGraphBytes) B)")

        // The footprint: the same store, the same files, read by the dictionary pass.
        HydrangeaMallocPressureRelief.run(reason: "gc-budget-test after the pass")
        let retained = Self.currentFootprint().flatMap { now in
            beforePass.map { now > $0 ? now - $0 : 0 }
        }
        let oldPeak = try peakFootprintDelta {
            let result = try oracle(
                root: root, heads: [], ledgerRoots: [],
                policy: HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600),
                now: Date())
            #expect(result.outcome == .completed)
        }
        #if canImport(Darwin)
        let newPeak = try #require(stats.peakFootprintDeltaBytes)
        print(
            "gc budget: graphBytes=\(stats.graphBytes) expectedGraphBytes=\(expectedGraphBytes) "
                + "oldPassPeakDeltaBytes=\(oldPeak.map(String.init) ?? "n/a") "
                + "newPassPeakDeltaBytes=\(newPeak) "
                + "postReliefRetainedDeltaBytes=\(retained.map(String.init) ?? "n/a")")
        // The serial verification run (`swift test --no-parallel`) sets it; the figures are process-wide.
        if ProcessInfo.processInfo.environment["HYDRANGEA_MEMORY_BUDGETS"] == "1" {
            let old = try #require(oldPeak)
            #expect(
                newPeak * 2 < old,
                "new pass peak \(newPeak) B against the dictionary pass's \(old) B")
        }
        // The footprint left after relief is printed above, not asserted: phys_footprint keeps
        // dirty freed pages (Darwin measured it equal to the pass's own peak), so it reflects
        // the allocator, not what is reachable.
        #else
        #expect(stats.peakFootprintDeltaBytes == nil)
        #expect(oldPeak == nil)
        #expect(retained == nil)
        #endif
    }

    // MARK: - Busy skips (canary 1027)

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    /// atlas on 1027 and 1033: the lock fold's lease was open whenever the pass came due. A lease
    /// that opens while the warm phase runs is still found where the pass stops suspending, its
    /// pass line saying why. (One already open when the pass is called is turned away before any
    /// work: `HydrangeaShardStoreGCLeaseEntryTests`.)
    @Test func aLeaseOpenedDuringTheWarmPhaseSkipsThePassWhereItStopsSuspending() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        for index in 0..<5 {
            try await putManifest(
                store, stream: .history, sessionID: "leased-\(index)", seq: 1, shards: [])
        }
        let leaseHeld = Latch()
        let release = Latch()
        let started = Flag()
        let project = projectUUID
        let acquired = Latch()
        let lease = Task {
            await leaseHeld.wait()
            await store.withProjectActivity(project: project) {
                await acquired.open()
                await release.wait()
            }
        }
        let warmed = Count()
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            warmed.increment()
            guard decoded == 2, started.claim() else { return }
            await leaseHeld.open()
            // Hold the warm phase until the lease task has taken its lease.
            await acquired.wait()
        }

        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(skipped.outcome == .skippedBusy)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.outcome == .skippedBusy)
        #expect(stats.busy == .activityLease)
        #expect(!stats.abortedBusy)
        #expect(stats.manifests == 5)
        #expect(stats.manifestsDecoded == 5)
        #expect(warmed.value == 5)
        #expect(stats.leaseHolder != nil)
        #expect(await store.garbageCollectionEntrySkip(project: projectUUID).reason == nil)
        #expect(await store.cachedManifestGraph(project: projectUUID)?.presentCount == 5)

        await release.open()
        await lease.value
        await store.setGarbageCollectionWarmHook(nil)
        let finished = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(finished.outcome == .reportOnly)
        let finishedStats = try #require(
            await store.garbageCollectionPassStats(project: projectUUID))
        #expect(finishedStats.busy == nil)
        #expect(finishedStats.manifestsDecoded == 0)
    }

    @Test func aPendingEvictionStopsTheWarmPhaseAndTurnsPassesAwayAtTheDoorWithOneLine() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        let shard = try await putShard(store, payload: "evicting")
        let history = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 1, shards: [shard])
        try await store.advanceHead(history.manifest.head(manifestID: history.id))
        for index in 0..<5 {
            try await putManifest(
                store, stream: .history, sessionID: "evicting-\(index)", seq: 1, shards: [])
        }
        final class Prepared: @unchecked Sendable {
            let lock = NSLock()
            var eviction: HydrangeaPreparedProjectEviction?
        }
        let prepared = Prepared()
        func prepare() async throws -> HydrangeaPreparedProjectEviction {
            let digest = try await store.headsDigest(project: projectUUID)
            guard case .prepared(let eviction) = await store.prepareEviction(
                project: projectUUID, expectedHeadsDigest: digest)
            else {
                Issue.record("eviction was not prepared")
                throw CancellationError()
            }
            return eviction
        }
        let digest = try await store.headsDigest(project: projectUUID)
        let started = Flag()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            guard decoded == 2, started.claim() else { return }
            if case .prepared(let eviction) = await store.prepareEviction(
                project: project, expectedHeadsDigest: digest)
            {
                prepared.lock.withLock { prepared.eviction = eviction }
            }
        }
        let aborted = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(aborted.outcome == .skippedBusy)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedBusy)
        #expect(stats.busy == .evictionPending)
        #expect(stats.manifestsDecoded == 2)
        let eviction = try #require(prepared.lock.withLock { prepared.eviction })

        // While it stays pending every pass is turned away at the door: no pass line, and one
        // entry line for the change of state however many passes come.
        let linesBefore = await store.garbageCollectionEntrySkip(project: projectUUID).linesLogged
        for _ in 0..<3 {
            #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
                == .skippedBusy)
        }
        let skip = await store.garbageCollectionEntrySkip(project: projectUUID)
        #expect(skip.reason == .evictionPending)
        #expect(skip.linesLogged == linesBefore + 1)
        #expect(await store.garbageCollectionPassStats(project: projectUUID) == stats)

        // Cancelled, the project is collected again, and a later skip is a new state, logged anew.
        try await store.cancelEviction(eviction)
        await store.setGarbageCollectionWarmHook(nil)
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        #expect(await store.garbageCollectionEntrySkip(project: projectUUID).reason == nil)
        let again = try await prepare()
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .skippedBusy)
        #expect(await store.garbageCollectionEntrySkip(project: projectUUID).linesLogged
            == linesBefore + 2)
        try await store.cancelEviction(again)
    }

    @Test func thePressureReliefSkipsOnlyAPassThatListedAndDecodedNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        let reliefs = Reliefs()
        await store.setGarbageCollectionPressureRelief { reliefs.record($0) }

        // A project the store holds nothing of: the trace root's pass on 1027. Nothing listed,
        // nothing decoded, nothing to hand back.
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        try await Task.sleep(for: .milliseconds(200))
        #expect(reliefs.seen.isEmpty)

        try await putManifest(store, stream: .history, sessionID: "o", seq: 1, shards: [])
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        for _ in 0..<200 where reliefs.seen.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(reliefs.seen.count == 1)

        // Everything cached: nothing decoded, but the pass built its listing, which is handed
        // back too.
        #expect(await store.collectGarbage(project: projectUUID, mode: .reportOnly).outcome
            == .reportOnly)
        let cached = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(cached.manifestsDecoded == 0)
        #expect(cached.manifests == 1)
        for _ in 0..<200 where reliefs.seen.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(reliefs.seen.count == 2)
    }

    /// The listing is sorted on `<fan-out>/<name>` rather than rendered paths. For a blob `put`
    /// wrote that is the id order; a file in a fan-out other than its own must still come where
    /// the dictionary pass's path order puts it.
    @Test func theListingKeepsTheDictionaryPassesPathOrderForAMisplacedFile() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        let manifests = projectDir(root).appendingPathComponent("manifests", isDirectory: true)
        // Two unreadable files: a canonical id in its own fan-out, and a stray name in a fan-out
        // that sorts first. By name alone the canonical id would be the first one reported.
        let canonical = String(repeating: "1", count: 64)
        for (fanOut, name) in [("11", canonical), ("00", "zz-stray")] {
            let dir = manifests.appendingPathComponent(fanOut, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("not a manifest".utf8).write(to: dir.appendingPathComponent(name))
        }
        let now = Date()
        let expected = try await runOracle(store, root: root, policy: HydrangeaRetention(), now: now)
        #expect(expected.outcome == .blockedUnreadableManifest)
        #expect(expected.blockedManifestID == "zz-stray")
        let report = await store.collectGarbage(project: projectUUID, mode: .reportOnly, now: now)
        #expect(report.outcome == .blockedUnreadableManifest)
        #expect(report.blockedReason?.manifestID == expected.blockedManifestID)
    }

    @Test func aBusyPassLineNamesWhatMadeItBusy() {
        var stats = HydrangeaGCPassStats(projectUUID: projectUUID, outcome: .skippedBusy)
        stats.busy = .activityLease
        #expect(stats.line.hasPrefix(
            "gc pass: project=6A1C2D3E outcome=skippedBusy busy=activityLease manifests="))
        stats.abortedBusy = true
        stats.busy = .evictionPending
        #expect(stats.line.hasPrefix(
            "gc pass: project=6A1C2D3E outcome=skippedBusy abortedBusy=true busy=evictionPending "))
    }

    /// The `.orphanOnly` counterpart of the eviction abort: aged orphans the pass would delete,
    /// and an eviction prepared two manifests into its warm phase. It stops there, removing
    /// nothing, and the same pass once the eviction is cancelled shows they were garbage.
    @Test func aPendingEvictionMidWarmLeavesAnOrphanPassDeletingNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        let policy = HydrangeaRetention(sweepMinAge: 3600)
        let shard = try await putShard(store, payload: "orphan-evicting-headed")
        let history = try await putManifest(
            store, stream: .history, sessionID: "h", seq: 1, shards: [shard])
        try await store.advanceHead(history.manifest.head(manifestID: history.id))
        for index in 0..<6 {
            let orphanShard = try await putShard(store, payload: "orphan-evicting-\(index)")
            try await putManifest(
                store, stream: .history, sessionID: "orphan-evicting-\(index)", seq: 1,
                shards: [orphanShard])
        }
        let old = Date().addingTimeInterval(-7200)
        for path in try projectFiles(root) where !path.hasSuffix(".json") {
            try setAge(projectDir(root).appendingPathComponent(path), old)
        }
        // The blobs alone: preparing and cancelling the eviction rewrite the heads files, which
        // are not the pass's to touch either way.
        func blobs() throws -> Set<String> {
            try projectFiles(root).filter { !$0.hasSuffix(".json") }
        }
        let before = try blobs()

        final class Prepared: @unchecked Sendable {
            let lock = NSLock()
            var eviction: HydrangeaPreparedProjectEviction?
        }
        let prepared = Prepared()
        let digest = try await store.headsDigest(project: projectUUID)
        let started = Flag()
        let project = projectUUID
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            guard decoded == 2, started.claim() else { return }
            if case .prepared(let eviction) = await store.prepareEviction(
                project: project, expectedHeadsDigest: digest)
            {
                prepared.lock.withLock { prepared.eviction = eviction }
            }
        }
        let aborted = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly)
        #expect(aborted.outcome == .skippedBusy)
        #expect(aborted.manifestFilesRemoved == 0 && aborted.shardFilesRemoved == 0
            && aborted.quarantineFilesRemoved == 0)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.abortedBusy)
        #expect(stats.busy == .evictionPending)
        #expect(stats.manifestsDecoded == 2)
        #expect(stats.bytesFreed == 0)
        #expect(try blobs() == before)
        let eviction = try #require(prepared.lock.withLock { prepared.eviction })

        try await store.cancelEviction(eviction)
        await store.setGarbageCollectionWarmHook(nil)
        let collected = await store.collectGarbage(
            project: projectUUID, policy: policy, mode: .orphanOnly)
        #expect(collected.outcome == .completed)
        #expect(collected.manifestFilesRemoved == 6)
        #expect(collected.shardFilesRemoved == 6)
        let removed = before.subtracting(try blobs())
        #expect(removed.count == 12)
    }

    /// The first pass after launch on 1027's largest project: a full warm phase, then the lock
    /// fold's lease where the pass stops suspending (opened here mid-warm: a lease already open at
    /// entry is turned away before any work and allocates nothing). It allocated the most of any
    /// pass, so it is the one most in need of the relief, `skippedBusy` or not.
    @Test func thePressureReliefFollowsAPassSkippedBusyAfterAFullWarm() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await makeStore(root: root)
        await settleStamps(store)
        for index in 0..<5 {
            try await putManifest(
                store, stream: .history, sessionID: "relief-\(index)", seq: 1, shards: [])
        }
        let reliefs = Reliefs()
        await store.setGarbageCollectionPressureRelief { reliefs.record($0) }
        let leaseHeld = Latch()
        let release = Latch()
        let started = Flag()
        let project = projectUUID
        let acquired = Latch()
        let lease = Task {
            await leaseHeld.wait()
            await store.withProjectActivity(project: project) {
                await acquired.open()
                await release.wait()
            }
        }
        await store.setGarbageCollectionWarmHook(every: 1) { _, decoded in
            guard decoded == 2, started.claim() else { return }
            await leaseHeld.open()
            await acquired.wait()
        }

        let skipped = await store.collectGarbage(project: projectUUID, mode: .reportOnly)
        #expect(skipped.outcome == .skippedBusy)
        let stats = try #require(await store.garbageCollectionPassStats(project: projectUUID))
        #expect(stats.busy == .activityLease)
        #expect(stats.manifests == 5)
        #expect(stats.manifestsDecoded == 5)
        for _ in 0..<200 where reliefs.seen.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(reliefs.seen == ["gc project=\(projectUUID.uuidString.prefix(8))"])

        await release.open()
        await lease.value
    }
}
