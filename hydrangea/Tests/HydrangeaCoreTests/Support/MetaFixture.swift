import Foundation
import HydrangeaProtocol

@testable import HydrangeaCore

// OPT-1.2: the synthetic metadata fixture generator, kept as permanent test support (freeze, h.1).
// Test-target code: it adds no public declaration to the package (it reads the store through
// `@testable import HydrangeaCore`, as the benchmark script does).
//
// It writes a store through the REAL store code only (`putShard`, `putManifest` of manifests sealed with
// `HydrangeaManifest.sealed(with:)`, `publishHeads` with `.checkpoint` and `.advance`, the writer
// epoch calls, the eviction calls), never a hand-written file, so what lands on disk is exactly what
// today's store writes: `heads.json`, `retention-roots.json`, `writer-epochs.json`,
// `usage-account.json`, `heads.evicting.json`, `eviction-history.json`, and the manifests and shards.
//
// Deterministic from a seed (SplitMix64; the synthetic project key is derived from the seed and is
// never printed). Shape:
// - worktree lanes: `writers` writers (`writer-0`, `writer-1`, writer-discriminated), each a chain of
//   checkpoints, every checkpoint a retained restore root of the next; shards in a sliding window of
//   three (two shared with the predecessor, one new);
// - transcript sessions: parent-linked chains of `.jsonlSegment` manifests; each segment references one
//   shard, NEW with a set probability, otherwise one of the session's last 8 (shared chunks); the tip is
//   the session's head;
// - garbage: unreferenced manifests (own shard each) and loose shards;
// - auxiliary state (every size): writer epochs for the project's writers, a measured usage account,
//   one project evicted (a `completed` record), one left PREPARED (an evicting sidecar on disk).
//
// Sizes: `tiny` (260 manifests; the normal suite, seconds), `canary50k` and `gc300k` (the freeze's
// two large ones, minutes; only behind the environment switch `HYDRANGEA_META_FIXTURE=canary50k|gc300k`,
// with `HYDRANGEA_META_FIXTURE_DIR` naming a folder on a disk with room, never the shared worktree).

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct MetaFixtureSpec: CustomStringConvertible {
    var name: String
    var seed: UInt64
    /// Worktree writers (writer-discriminated lanes), each a chain of checkpoints; every checkpoint
    /// after the first retains its predecessor (one retained-restore root per checkpoint).
    var writers: Int
    var checkpointsPerWriter: Int
    /// Transcript sessions, each a parent-linked chain of `segmentsPerSession` manifests; the tip is
    /// the session's head.
    var sessions: Int
    var segmentsPerSession: Int
    /// Probability (per mille) that a transcript segment references a NEW shard (else it shares one
    /// of its session's last 8 shards).
    var newShardPerMille: Int
    /// Unreferenced manifests (each with its own shard) and loose shards: garbage.
    var garbageManifests: Int
    var garbageShards: Int
    var shardBytes: Int = 96

    var totalManifests: Int {
        writers * checkpointsPerWriter + sessions * segmentsPerSession + garbageManifests
    }

    var description: String {
        "\(name) seed=\(seed) writers=\(writers)x\(checkpointsPerWriter) sessions=\(sessions)x\(segmentsPerSession) "
            + "newShard=\(newShardPerMille)/1000 garbage=\(garbageManifests)m+\(garbageShards)s manifests=\(totalManifests)"
    }

    static func named(_ name: String, seed: UInt64 = 1209) -> MetaFixtureSpec {
        switch name {
        case "gc300k":
            return MetaFixtureSpec(
                name: name, seed: seed, writers: 2, checkpointsPerWriter: 10_000, sessions: 2_000,
                segmentsPerSession: 140, newShardPerMille: 200, garbageManifests: 3_000,
                garbageShards: 3_000)
        case "mid5k":
            // A size a Mac can generate with real `F_FULLFSYNC` in minutes (the two large ones
            // would take hours there): 4,000 heads, 1,000 retained roots.
            return MetaFixtureSpec(
                name: name, seed: seed, writers: 2, checkpointsPerWriter: 500, sessions: 4_000,
                segmentsPerSession: 1, newShardPerMille: 1000, garbageManifests: 100,
                garbageShards: 100)
        case "canary50k":
            // About the incident's file sizes (heads ~13 MB, ledger ~19 MB).
            return MetaFixtureSpec(
                name: name, seed: seed, writers: 2, checkpointsPerWriter: 12_500, sessions: 25_000,
                segmentsPerSession: 1, newShardPerMille: 1000, garbageManifests: 1_000,
                garbageShards: 1_000)
        default:
            return MetaFixtureSpec(
                name: "tiny", seed: seed, writers: 2, checkpointsPerWriter: 50, sessions: 50,
                segmentsPerSession: 3, newShardPerMille: 500, garbageManifests: 10, garbageShards: 10)
        }
    }

    /// `HYDRANGEA_META_FIXTURE` = `canary50k` | `gc300k`; anything else (or unset) is `tiny`.
    static var selectedByEnvironment: MetaFixtureSpec {
        named(ProcessInfo.processInfo.environment["HYDRANGEA_META_FIXTURE"] ?? "tiny")
    }

    /// True for the two large sizes.
    var isLarge: Bool { name != "tiny" }

    var projectUUID: UUID {
        UUID(uuidString: String(format: "5A1E0000-0000-4000-8000-%012llX", seed & 0xFFFF_FFFF_FFFF))!
    }

    /// A second and a third project, for the eviction records.
    var evictedProjectUUID: UUID {
        UUID(uuidString: String(format: "5A1E0001-0000-4000-8000-%012llX", seed & 0xFFFF_FFFF_FFFF))!
    }

    var pendingProjectUUID: UUID {
        UUID(uuidString: String(format: "5A1E0002-0000-4000-8000-%012llX", seed & 0xFFFF_FFFF_FFFF))!
    }

    /// Synthetic, seed-derived; never printed.
    func projectKey(salt: UInt64 = 0) throws -> HydrangeaCrypto.ProjectKey {
        var rng = SplitMix64(state: seed ^ 0x5EED_0000_0000_0001 ^ salt)
        var bytes = Data(count: 32)
        for index in 0..<32 { bytes[index] = UInt8(truncatingIfNeeded: rng.next()) }
        return try HydrangeaCrypto.ProjectKey(bytes: bytes)
    }
}

enum MetaFixtureError: Error { case publication(String), missing(String), eviction(String) }

/// A generated store: where it is, what it holds, how long it took.
struct MetaFixture {
    let spec: MetaFixtureSpec
    let root: URL
    let shardCount: Int
    let milliseconds: Int

    var project: UUID { spec.projectUUID }

    /// A scratch folder for a fixture of `spec`: the system temporary directory for `tiny`, and
    /// `HYDRANGEA_META_FIXTURE_DIR` (required) for the large ones, so a large fixture is never made
    /// on a disk nobody chose.
    static func scratchRoot(for spec: MetaFixtureSpec) throws -> URL {
        let base: URL
        if spec.isLarge {
            guard let chosen = ProcessInfo.processInfo.environment["HYDRANGEA_META_FIXTURE_DIR"],
                  chosen.hasPrefix("/")
            else { throw MetaFixtureError.missing("HYDRANGEA_META_FIXTURE_DIR") }
            base = URL(fileURLWithPath: chosen, isDirectory: true)
        } else {
            base = FileManager.default.temporaryDirectory
        }
        let root = base.appendingPathComponent("hydrangea-meta-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A store over the fixture's root with the fixture project's key (a fresh instance: a "new
    /// start" reading what the generator wrote).
    func openStore() throws -> HydrangeaShardStore {
        let keys = [
            spec.projectUUID: try spec.projectKey(),
            spec.evictedProjectUUID: try spec.projectKey(salt: 1),
            spec.pendingProjectUUID: try spec.projectKey(salt: 2),
        ]
        return HydrangeaShardStore(root: root, keyProvider: { keys[$0] })
    }

    /// Generates the fixture into `root` (created if missing).
    static func generate(spec: MetaFixtureSpec, root: URL) async throws -> MetaFixture {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var shardCount = 0
        let clock = ContinuousClock()
        let start = clock.now
        var rng = SplitMix64(state: spec.seed)
        let baseMs: UInt64 = 1_752_000_000_000

        func store(for project: UUID, key: HydrangeaCrypto.ProjectKey) -> HydrangeaShardStore {
            HydrangeaShardStore(root: root, keyProvider: { _ in key })
        }
        func newShard(
            _ store: HydrangeaShardStore, project: UUID
        ) async throws -> HydrangeaManifest.ShardRef {
            var bytes = Data(count: spec.shardBytes)
            bytes.withUnsafeMutableBytes { raw in
                var index = 0
                while index < raw.count {
                    var word = rng.next()
                    withUnsafeBytes(of: &word) { source in
                        for offset in 0..<Swift.min(8, raw.count - index) { raw[index + offset] = source[offset] }
                    }
                    index += 8
                }
            }
            let id = HydrangeaCrypto.blobID(bytes)
            try await store.putShard(ciphertext: bytes, expectedID: id, projectUUID: project)
            shardCount += 1
            return .init(id: id, byteCount: UInt64(bytes.count))
        }
        func put(
            _ manifest: HydrangeaManifest, _ store: HydrangeaShardStore, _ crypto: HydrangeaCrypto,
            project: UUID
        ) async throws -> String {
            let sealed = try manifest.sealed(with: crypto)
            try await store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
            return sealed.id
        }
        func publish(_ publications: [HydrangeaHeadPublication], _ store: HydrangeaShardStore) async throws {
            var offset = 0
            while offset < publications.count {
                let slice = Array(publications[offset..<Swift.min(publications.count, offset + 640)])
                let results = await store.publishHeads(slice)
                for (index, result) in results.enumerated() where !result.isPublished {
                    throw MetaFixtureError.publication("\(offset + index): \(result)")
                }
                offset += slice.count
            }
        }

        // The main project.
        let project = spec.projectUUID
        let key = try spec.projectKey()
        let crypto = HydrangeaCrypto(projectKey: key)
        let main = store(for: project, key: key)

        // 1. Worktree checkpoint chains, shards in a sliding window of three.
        for writer in 0..<spec.writers {
            let device = "writer-\(writer)"
            var window: [HydrangeaManifest.ShardRef] = []
            var previous: HydrangeaHead?
            var publications: [HydrangeaHeadPublication] = []
            for seq in 1...UInt64(spec.checkpointsPerWriter) {
                window.append(try await newShard(main, project: project))
                if window.count > 3 { window.removeFirst() }
                let manifest = HydrangeaManifest(
                    project: .init(uuid: project), stream: .worktreeSnapshot, sessionID: nil,
                    ownerDeviceID: device, ownerGeneration: 1, snapshotSeq: seq, parentManifest: nil,
                    payloadKind: .gitPack, shards: window, createdAtMs: baseMs + seq)
                let id = try await put(manifest, main, crypto, project: project)
                let head = manifest.head(manifestID: id)
                let roots: [HydrangeaRetainedRestoreRoot] = previous.map {
                    [HydrangeaRetainedRestoreRoot(
                        manifestID: $0.manifestID, ownerGeneration: $0.ownerGeneration,
                        snapshotSeq: $0.snapshotSeq, successorCheckpointManifestID: id)]
                } ?? []
                publications.append(.checkpoint(HydrangeaHead(
                    key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
                    snapshotSeq: head.snapshotSeq,
                    retention: HydrangeaHeadRetention(retainedRestoreRoots: roots),
                    ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)))
                previous = head
                if publications.count >= 640 {
                    try await publish(publications, main)
                    publications.removeAll()
                }
            }
            try await publish(publications, main)
        }

        // 2. Transcript sessions: parent-linked segment chains, shards partly shared in a session.
        var sessionHeads: [HydrangeaHeadPublication] = []
        for session in 0..<spec.sessions {
            let device = "writer-\(session % Swift.max(1, spec.writers))"
            var recent: [HydrangeaManifest.ShardRef] = []
            var parent: String?
            var offset: UInt64 = 0
            var tip: HydrangeaHead?
            for seq in 1...UInt64(spec.segmentsPerSession) {
                let shard: HydrangeaManifest.ShardRef
                if recent.isEmpty || Int(rng.next() % 1000) < spec.newShardPerMille {
                    shard = try await newShard(main, project: project)
                    recent.append(shard)
                    if recent.count > 8 { recent.removeFirst() }
                } else {
                    shard = recent[Int(rng.next() % UInt64(recent.count))]
                }
                let manifest = HydrangeaManifest(
                    project: .init(uuid: project), stream: .nativeTranscript,
                    sessionID: "session-\(session)", ownerDeviceID: device, ownerGeneration: 1,
                    snapshotSeq: seq, parentManifest: parent, payloadKind: .jsonlSegment,
                    segmentOffset: offset, shards: [shard], createdAtMs: baseMs + seq)
                let id = try await put(manifest, main, crypto, project: project)
                parent = id
                offset += shard.byteCount
                tip = manifest.head(manifestID: id)
            }
            if let tip { sessionHeads.append(.advance(tip)) }
            if sessionHeads.count >= 640 {
                try await publish(sessionHeads, main)
                sessionHeads.removeAll()
            }
        }
        try await publish(sessionHeads, main)

        // 3. Garbage: unreferenced manifests (own shard each) and loose shards.
        for index in 0..<spec.garbageManifests {
            let shard = try await newShard(main, project: project)
            _ = try await put(
                HydrangeaManifest(
                    project: .init(uuid: project), stream: .nativeTranscript, sessionID: "gone-\(index)",
                    ownerDeviceID: "writer-0", ownerGeneration: 1, snapshotSeq: 1, parentManifest: nil,
                    payloadKind: .jsonlSegment, segmentOffset: 0, shards: [shard], createdAtMs: baseMs),
                main, crypto, project: project)
        }
        for _ in 0..<spec.garbageShards { _ = try await newShard(main, project: project) }

        // 4. Auxiliary state through the real calls: writer epochs (one bumped), a measured usage
        //    account, then two more projects: one evicted (completed record), one prepared.
        for writer in 0..<spec.writers {
            _ = try await main.ensureWriterEpoch(
                projectUUID: project, writerDeviceID: "writer-\(writer)", atLeast: UInt64(writer + 1),
                updatedAtMs: baseMs + UInt64(writer))
        }
        _ = try await main.incrementWriterEpoch(
            projectUUID: project, writerDeviceID: "writer-0", updatedAtMs: baseMs + 99)
        _ = await main.usage(project: project)
        await main.flushUsageAccounts()

        for (uuid, salt) in [(spec.evictedProjectUUID, UInt64(1)), (spec.pendingProjectUUID, UInt64(2))] {
            let key = try spec.projectKey(salt: salt)
            let crypto = HydrangeaCrypto(projectKey: key)
            let other = store(for: uuid, key: key)
            let shard = try await newShard(other, project: uuid)
            let manifest = HydrangeaManifest(
                project: .init(uuid: uuid), stream: .nativeTranscript, sessionID: "session-x",
                ownerDeviceID: "writer-0", ownerGeneration: 1, snapshotSeq: 1, parentManifest: nil,
                payloadKind: .jsonlSegment, segmentOffset: 0, shards: [shard], createdAtMs: baseMs)
            let id = try await put(manifest, other, crypto, project: uuid)
            try await publish([.advance(manifest.head(manifestID: id))], other)
            let digest = try await other.headsDigest(project: uuid)
            guard case .prepared(let prepared) = await other.prepareEviction(
                project: uuid, expectedHeadsDigest: digest)
            else { throw MetaFixtureError.eviction("prepare") }
            if uuid == spec.evictedProjectUUID {
                _ = try await other.commitEviction(prepared)
            }
            // The pending project stays PREPARED: `heads.evicting.json` is on disk beside an
            // empty `heads.json`.
        }

        let end = clock.now
        let parts = (end - start).components
        let milliseconds = Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
        return MetaFixture(spec: spec, root: root, shardCount: shardCount, milliseconds: milliseconds)
    }
}
