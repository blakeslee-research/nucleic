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

    // MARK: - The graph itself

    // MARK: - The age check reads one lstat (1043)

    // MARK: - Memory budget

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

}
