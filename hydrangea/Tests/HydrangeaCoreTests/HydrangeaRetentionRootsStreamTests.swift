import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Owner decision 2026-10-31: a head's retained restore roots leave the head for the
/// `org.hydrangea.retention.roots` view, and every root is kept. These pin the model
/// (`HydrangeaRetentionRoots`): the bounded tail, the canonical digest, completion from a known
/// list or from pages, custody equivalence, and the coordinator reading tail-then-stream.
@Suite("Hydrangea retention roots stream", .serialized)
struct HydrangeaRetentionRootsStreamTests {
    private let projectUUID = UUID(uuidString: "6B7C8D9E-0F1A-4234-8567-89ABCDEF0123")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    private var worktreeKey: HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1")
    }

    // MARK: - Synthetic roots

    private static func hex(_ value: Int, salt: String) -> String {
        let seed = Data("\(salt)-\(value)".utf8)
        return HydrangeaCrypto.blobID(seed)
    }

    /// `count` roots in producer order, shaped like real ones (two 64-hex ids each).
    private static func roots(_ count: Int) -> [HydrangeaRetainedRestoreRoot] {
        (0..<count).map { index in
            HydrangeaRetainedRestoreRoot(
                manifestID: hex(index, salt: "root"), ownerGeneration: 1,
                snapshotSeq: UInt64(index + 1),
                successorCheckpointManifestID: hex(index + 1, salt: "root"))
        }
    }

    private func head(roots: [HydrangeaRetainedRestoreRoot]) -> HydrangeaHead {
        HydrangeaHead(
            key: worktreeKey, manifestID: Self.hex(roots.count, salt: "root"),
            ownerGeneration: 1, snapshotSeq: UInt64(roots.count + 1),
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
    }

    // MARK: - Bounded heads

    @Test func aSeventyThousandRootHeadEncodesUnderOneMiBBounded() throws {
        let full = head(roots: Self.roots(70_000))
        #expect(try ProtocolJSON.encode(full).count > 14_000_000)

        for stateSummary in [true, false] {
            let bounded = HydrangeaRetentionRoots.bounded(full, stateSummary: stateSummary)
            let json = try ProtocolJSON.encode(bounded)
            let cbor = try CBOREncoder().encode(bounded)
            #expect(json.count < 1024 * 1024)
            #expect(cbor.count < 1024 * 1024)
            // ~14 KB of roots plus the head: the frame never comes near the cap again.
            #expect(json.count < 32 * 1024)
            let retention = try #require(bounded.retention)
            #expect(
                retention.retainedRestoreRoots
                    == Array(full.retention!.retainedRestoreRoots.suffix(64)))
            #expect(retention.retainedRestoreRootCount == (stateSummary ? 70_000 : nil))
            #expect(HydrangeaRetentionRoots.isPartial(bounded) == stateSummary)
        }
        // The head keeps its identity: only the retention is bounded.
        let bounded = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        #expect(bounded.manifestID == full.manifestID)
        #expect(bounded.snapshotSeq == full.snapshotSeq)
    }

    // MARK: - Digest

    @Test func theDigestIsPinnedAndDeterministicAcrossEncodeAndDecode() throws {
        let pinned = [
            HydrangeaRetainedRestoreRoot(
                manifestID: String(repeating: "a", count: 64), ownerGeneration: 1, snapshotSeq: 1,
                successorCheckpointManifestID: String(repeating: "b", count: 64)),
            HydrangeaRetainedRestoreRoot(
                manifestID: String(repeating: "b", count: 64), ownerGeneration: 1, snapshotSeq: 2,
                successorCheckpointManifestID: String(repeating: "c", count: 64)),
        ]
        // Golden: SHA-256 over the domain line and each field as a netstring.
        #expect(
            HydrangeaRetentionRoots.digest(pinned)
                == "163ed086ae107d835354f6097306ce1b78d5b1eb20b2a672633c4220ea469f1d")
        #expect(
            HydrangeaRetentionRoots.digest([])
                == "1c47e6771aab3b77a7e64409eb883fd89143ac6b5848c0f985ea44fdc17a96cd")

        let roots = Self.roots(1_000)
        let digest = HydrangeaRetentionRoots.digest(roots)
        let viaJSON = try ProtocolJSON.decode(
            [HydrangeaRetainedRestoreRoot].self, from: ProtocolJSON.encode(roots))
        let viaCBOR = try CBORDecoder().decode(
            [HydrangeaRetainedRestoreRoot].self, from: CBOREncoder().encode(roots))
        #expect(HydrangeaRetentionRoots.digest(viaJSON) == digest)
        #expect(HydrangeaRetentionRoots.digest(viaCBOR) == digest)
        // The incremental form a receiver uses (prefix, then tail) is the same function.
        var digester = HydrangeaRetentionRoots.Digester()
        digester.add(roots[..<936])
        digester.add(roots[936...])
        #expect(digester.finalize() == digest)

        // The digest a host states survives both wire dialects unchanged, so both sides compare
        // the same string.
        let bounded = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: true)
        let decodedJSON = try ProtocolJSON.decode(
            HydrangeaHead.self, from: ProtocolJSON.encode(bounded))
        let decodedCBOR = try CBORDecoder().decode(
            HydrangeaHead.self, from: CBOREncoder().encode(bounded))
        #expect(decodedJSON == bounded)
        #expect(decodedCBOR == bounded)
        #expect(decodedJSON.retention?.retainedRestoreRootsDigest == digest)
    }

    // MARK: - Completion

    @Test func pagesReassembleInOrderAndValidateTheDigest() throws {
        let roots = Self.roots(1_000)
        let partial = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: true)

        // From scratch: everything before the tail, in pages.
        let header = HydrangeaRetentionRoots.header(for: roots, haveCount: nil, haveDigest: nil)
        #expect(header.count == 1_000)
        #expect(header.start == 0)
        #expect(header.end == 936)
        #expect(header.digest == HydrangeaRetentionRoots.digest(roots))
        let perPage = HydrangeaRetentionRoots.rootsPerPage(maxBytes: 64 * 1024 / 10)
        var middle: [HydrangeaRetainedRestoreRoot] = []
        var offset = header.start
        while offset < header.end {
            let count = min(perPage, header.end - offset)
            let blob = try HydrangeaRetentionRoots.encodePage(roots[offset..<(offset + count)])
            #expect(blob.count <= 64 * 1024 / 10)
            middle += try HydrangeaRetentionRoots.decodePage(blob)
            offset += count
        }
        let assembled = try #require(
            HydrangeaRetentionRoots.assembled(partial, header: header, known: [], middle: middle))
        #expect(assembled == head(roots: roots))

        // With a proven prefix the host skips it, and the client supplies it.
        let known = Array(roots[..<700])
        let resumed = HydrangeaRetentionRoots.header(
            for: roots, haveCount: 700, haveDigest: HydrangeaRetentionRoots.digest(known))
        #expect(resumed.start == 700)
        #expect(
            HydrangeaRetentionRoots.assembled(
                partial, header: resumed, known: known, middle: Array(roots[700..<936]))
                == head(roots: roots))
        // A prefix the host does not agree with is ignored: it sends from the start.
        #expect(
            HydrangeaRetentionRoots.header(for: roots, haveCount: 700, haveDigest: "00").start
                == 0)

        // Pages out of order, short, or with a substituted root never validate.
        #expect(
            HydrangeaRetentionRoots.assembled(
                partial, header: header, known: [], middle: middle.reversed()) == nil)
        #expect(
            HydrangeaRetentionRoots.assembled(
                partial, header: header, known: [], middle: Array(middle.dropLast())) == nil)
        var swapped = middle
        swapped[5] = Self.roots(2_000)[1_500]
        #expect(
            HydrangeaRetentionRoots.assembled(
                partial, header: header, known: [], middle: swapped) == nil)
        // A header for some other list (the host moved on) is refused before any digest work.
        let other = HydrangeaRetentionRoots.header(
            for: Self.roots(1_001), haveCount: nil, haveDigest: nil)
        #expect(
            HydrangeaRetentionRoots.assembled(partial, header: other, known: [], middle: middle)
                == nil)
    }

    // MARK: - Coordinator: tail, then stream

    private final class RootsStream: @unchecked Sendable {
        private let lock = NSLock()
        private var serving = true
        private var calls: [(peer: String, known: Int)] = []

        func setServing(_ value: Bool) { lock.withLock { serving = value } }
        var isServing: Bool { lock.withLock { serving } }
        func record(_ peer: String, known: Int) { lock.withLock { calls.append((peer, known)) } }
        var callCount: Int { lock.withLock { calls.count } }
    }

    /// A receiver whose peer `owner` serves `source` the way a capable host does: every head
    /// bounded to `tail` with its count and digest, the full list only through the roots stream
    /// (paged through the channel's own page encoding).
    private func makeReceiver(
        root: URL, source: HydrangeaShardStore, tail: Int, stream: RootsStream
    ) -> (store: HydrangeaShardStore, coordinator: HydrangeaSyncCoordinator) {
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("receiver", isDirectory: true),
            keyProvider: { [key] _ in key })
        let projectUUID = self.projectUUID
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { _, project in
                Array(await source.writerHeads(projectUUID: project ?? projectUUID).values).map {
                    HydrangeaRetentionRoots.bounded($0, stateSummary: true, tail: tail)
                }
            },
            fetchManifests: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await source.manifestBlob(id: id, projectUUID: project) }
                return result
            },
            fetchShards: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await source.shard(id: id, projectUUID: project) }
                return result
            },
            fetchRetainedRoots: { peer, head, known in
                stream.record(peer, known: known.count)
                guard stream.isServing,
                    let held = await source.writerHeads(projectUUID: projectUUID)[
                        HydrangeaStoredHeadKey(head: head)],
                    held.manifestID == head.manifestID,
                    let roots = held.retention?.retainedRestoreRoots
                else { return nil }
                let header = HydrangeaRetentionRoots.header(
                    for: roots, haveCount: nil, haveDigest: nil, tail: tail)
                var middle: [HydrangeaRetainedRestoreRoot] = []
                var offset = header.start
                while offset < header.end {
                    let count = min(2, header.end - offset)
                    guard let page = try? HydrangeaRetentionRoots.encodePage(
                        roots[offset..<(offset + count)]),
                        let decoded = try? HydrangeaRetentionRoots.decodePage(page)
                    else { return nil }
                    middle += decoded
                    offset += count
                }
                return HydrangeaRetentionRoots.assembled(
                    head, header: header, known: known, middle: middle)?
                    .retention?.retainedRestoreRoots
            })
        return (
            store,
            HydrangeaSyncCoordinator(
                store: store, keyProvider: { [key] _ in key }, transport: transport))
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-roots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func putWorktreeManifest(
        on store: HydrangeaShardStore, seq: UInt64
    ) async throws -> (manifestID: String, shardID: String, manifest: HydrangeaManifest) {
        let sealed = try crypto.seal(Data("wt-roots-\(seq)".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: .worktreeSnapshot, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: seq, parentManifest: nil,
            payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        return (sealedManifest.id, sealed.id, manifest)
    }

    /// Extends the owner's worktree lane by parentless checkpoints until it holds `checkpoints`,
    /// each retaining every severed predecessor, as `checkpointRetention` does. Returns the head
    /// and every checkpoint's ids, oldest first.
    @discardableResult
    private func extendRetainingLane(
        on store: HydrangeaShardStore, to checkpoints: Int,
        made: inout [(manifestID: String, shardID: String)]
    ) async throws -> HydrangeaHead {
        var current = await store.heads(projectUUID: projectUUID)[worktreeKey]
        var roots = current?.retention?.retainedRestoreRoots ?? []
        for seq in (made.count + 1)...checkpoints {
            let next = try await putWorktreeManifest(on: store, seq: UInt64(seq))
            made.append((next.manifestID, next.shardID))
            guard let previous = current else {
                let first = next.manifest.head(manifestID: next.manifestID)
                try await store.advanceHead(first)
                current = first
                continue
            }
            roots.append(
                HydrangeaRetainedRestoreRoot(
                    manifestID: previous.manifestID, ownerGeneration: 1,
                    snapshotSeq: previous.snapshotSeq,
                    successorCheckpointManifestID: next.manifestID))
            let head = HydrangeaHead(
                key: worktreeKey, manifestID: next.manifestID, ownerGeneration: 1,
                snapshotSeq: UInt64(seq),
                retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
            try await store.advanceHeadWithRetention(head)
            current = head
        }
        return try #require(current)
    }

    @Test func aBoundedHeadNobodyCanCompleteIsNeverAdoptedAndSaysWhy() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 6, made: &made)
        let stream = RootsStream()
        stream.setServing(false)
        let receiver = makeReceiver(root: root, source: owner, tail: 2, stream: stream)

        await receiver.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])

        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)
        #expect(
            await receiver.coordinator.retainedRootBlocks()[
                HydrangeaStoredHeadKey(streamKey: worktreeKey)]
                == .rootsIncomplete(count: 5, held: 2))
        #expect(stream.callCount == 1)

        // The stream comes back: the next pass completes and adopts, and the block clears.
        stream.setServing(true)
        await receiver.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == full)
        #expect(await receiver.coordinator.retainedRootBlocks().isEmpty)
    }

    // MARK: - Review follow-ups

    /// Finding 13: the store refuses a partial head outright.
    @Test func theStoreRefusesToAdvanceOntoAPartialHead() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 5, made: &made)
        let mirror = HydrangeaShardStore(
            root: root.appendingPathComponent("mirror", isDirectory: true),
            keyProvider: { [key] _ in key })
        let partial = HydrangeaRetentionRoots.bounded(full, stateSummary: true, tail: 2)

        do {
            try await mirror.advanceHead(partial)
            Issue.record("a partial head was stored")
        } catch HydrangeaStoreError.partialRetention(let refusedKey, let manifestID) {
            #expect(refusedKey == worktreeKey)
            #expect(manifestID == full.manifestID)
        }
        #expect(await mirror.heads(projectUUID: projectUUID)[worktreeKey] == nil)
    }

    // MARK: - Final review follow-ups

}
