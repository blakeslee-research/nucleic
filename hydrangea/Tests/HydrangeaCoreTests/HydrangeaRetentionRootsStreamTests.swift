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

    /// What a build that predates the count/digest fields decodes a head's retention as.
    private struct LegacyRetention: Decodable {
        let v: Int
        let retainedRestoreRoots: [HydrangeaRetainedRestoreRoot]
    }

    private struct LegacyHead: Decodable {
        let key: HydrangeaStreamKey
        let manifestID: String
        let retention: LegacyRetention?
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

    @Test func aHeadWithinTheTailIsServedByteIdentical() throws {
        let small = head(roots: Self.roots(64))
        let bounded = HydrangeaRetentionRoots.bounded(small, stateSummary: true)
        #expect(bounded == small)
        #expect(try ProtocolJSON.encode(bounded) == ProtocolJSON.encode(small))
        let legacy = HydrangeaHead(
            key: worktreeKey, manifestID: Self.hex(1, salt: "m"), ownerGeneration: 1,
            snapshotSeq: 1)
        #expect(HydrangeaRetentionRoots.bounded(legacy, stateSummary: true) == legacy)
        // An empty assertion is a licence, not an absence: it is served exactly as it is.
        let empty = head(roots: [])
        #expect(HydrangeaRetentionRoots.bounded(empty, stateSummary: true) == empty)
    }

    @Test func anOlderPeerDecodesTheBoundedHeadWithTheTailOnly() throws {
        let full = head(roots: Self.roots(500))
        for stateSummary in [true, false] {
            let bounded = HydrangeaRetentionRoots.bounded(full, stateSummary: stateSummary)
            let legacy = try ProtocolJSON.decode(
                LegacyHead.self, from: ProtocolJSON.encode(bounded))
            #expect(legacy.manifestID == full.manifestID)
            #expect(legacy.retention?.v == 1)
            #expect(legacy.retention?.retainedRestoreRoots.count == 64)
            #expect(
                legacy.retention?.retainedRestoreRoots
                    == Array(full.retention!.retainedRestoreRoots.suffix(64)))
            let cbor = try CBORDecoder().decode(
                LegacyHead.self, from: try CBOREncoder().encode(bounded))
            #expect(cbor.retention?.retainedRestoreRoots.count == 64)
        }
        // A client that cannot page never sees the summary keys at all.
        let tailOnly = try String(
            decoding: ProtocolJSON.encode(
                HydrangeaRetentionRoots.bounded(full, stateSummary: false)), as: UTF8.self)
        #expect(!tailOnly.contains("retainedRestoreRootCount"))
        #expect(!tailOnly.contains("retainedRestoreRootsDigest"))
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

    @Test func theDigestSeesOrderEveryFieldAndFieldBoundaries() {
        let roots = Self.roots(3)
        let digest = HydrangeaRetentionRoots.digest(roots)
        #expect(HydrangeaRetentionRoots.digest(roots.reversed()) != digest)
        #expect(HydrangeaRetentionRoots.digest(roots.dropLast()) != digest)
        let base = roots[0]
        let variants = [
            HydrangeaRetainedRestoreRoot(
                manifestID: base.manifestID + "0", ownerGeneration: base.ownerGeneration,
                snapshotSeq: base.snapshotSeq,
                successorCheckpointManifestID: base.successorCheckpointManifestID),
            HydrangeaRetainedRestoreRoot(
                manifestID: base.manifestID, ownerGeneration: 2, snapshotSeq: base.snapshotSeq,
                successorCheckpointManifestID: base.successorCheckpointManifestID),
            HydrangeaRetainedRestoreRoot(
                manifestID: base.manifestID, ownerGeneration: base.ownerGeneration,
                snapshotSeq: 99, successorCheckpointManifestID: base.successorCheckpointManifestID),
            HydrangeaRetainedRestoreRoot(
                manifestID: base.manifestID, ownerGeneration: base.ownerGeneration,
                snapshotSeq: base.snapshotSeq, successorCheckpointManifestID: ""),
        ]
        for variant in variants {
            #expect(HydrangeaRetentionRoots.digest([variant] + roots.dropFirst()) != digest)
        }
        // Netstrings: moving bytes between adjacent fields changes the digest.
        let split = HydrangeaRetainedRestoreRoot(
            manifestID: "ab", ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: "c")
        let shifted = HydrangeaRetainedRestoreRoot(
            manifestID: "a", ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: "bc")
        #expect(HydrangeaRetentionRoots.digest([split]) != HydrangeaRetentionRoots.digest([shifted]))
    }

    // MARK: - Completion

    @Test func aBoundedHeadCompletesFromTheLanesPreviousList() throws {
        let previous = Self.roots(300)
        let current = Self.roots(301)  // one more checkpoint: the producer appends at the end
        let partial = HydrangeaRetentionRoots.bounded(head(roots: current), stateSummary: true)

        let completed = try #require(HydrangeaRetentionRoots.completed(partial, from: previous))
        #expect(completed.retention?.retainedRestoreRoots == current)
        #expect(completed.retention?.retainedRestoreRootCount == nil)
        #expect(completed == head(roots: current))
        #expect(!HydrangeaRetentionRoots.isPartial(completed))

        // More than a tail's worth of checkpoints behind: the prefix is not held, so page.
        #expect(HydrangeaRetentionRoots.completed(partial, from: Self.roots(200)) == nil)
        // A known list that disagrees (a retirement, a different lane) never completes it.
        var tampered = previous
        tampered[10] = HydrangeaRetainedRestoreRoot(
            manifestID: Self.hex(10, salt: "other"), ownerGeneration: 1, snapshotSeq: 11,
            successorCheckpointManifestID: previous[10].successorCheckpointManifestID)
        #expect(HydrangeaRetentionRoots.completed(partial, from: tampered) == nil)
        #expect(HydrangeaRetentionRoots.completed(partial, from: []) == nil)
        // A full head needs no completion.
        #expect(HydrangeaRetentionRoots.completed(head(roots: current), from: previous) == nil)
    }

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

    @Test func aBoundedHeadAndItsFullListAreTheSameClaim() {
        let roots = Self.roots(200)
        let full = head(roots: roots).retention
        let bounded = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: true)
            .retention
        let tailOnly = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: false)
            .retention
        #expect(HydrangeaRetentionRoots.equivalent(full, bounded))
        #expect(HydrangeaRetentionRoots.equivalent(bounded, full))
        #expect(HydrangeaRetentionRoots.equivalent(bounded, bounded))
        // What an older build stores after receiving the bounded head claims only its tail.
        #expect(!HydrangeaRetentionRoots.equivalent(full, tailOnly))
        #expect(!HydrangeaRetentionRoots.equivalent(bounded, tailOnly))
        // A digest no full list matches claims nothing more.
        let forged = HydrangeaHeadRetention(
            retainedRestoreRoots: bounded!.retainedRestoreRoots,
            retainedRestoreRootCount: 200, retainedRestoreRootsDigest: String(repeating: "0", count: 64))
        #expect(!HydrangeaRetentionRoots.equivalent(full, forged))
        // Nor does a right digest beside a tail that is not the list's newest roots.
        let wrongTail = HydrangeaHeadRetention(
            retainedRestoreRoots: Array(roots.prefix(64)), retainedRestoreRootCount: 200,
            retainedRestoreRootsDigest: HydrangeaRetentionRoots.digest(roots))
        #expect(!HydrangeaRetentionRoots.equivalent(full, wrongTail))
        #expect(!HydrangeaRetentionRoots.equivalent(nil, bounded))
        #expect(HydrangeaRetentionRoots.equivalent(nil, nil))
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

    @Test func theCoordinatorAdoptsABoundedHeadByFetchingTheRootsBeyondItsTail() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 7, made: &made)
        #expect(full.retention?.retainedRestoreRoots.count == 6)
        let stream = RootsStream()
        let receiver = makeReceiver(root: root, source: owner, tail: 2, stream: stream)
        let pushed = HydrangeaRetentionRoots.bounded(full, stateSummary: true, tail: 2)
        #expect(HydrangeaRetentionRoots.isPartial(pushed))

        await receiver.coordinator.observeHeadAdvanced(pushed, from: "owner")

        #expect(stream.callCount == 1)
        // The store persists the full list, never the partial head.
        let adopted = try #require(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey])
        #expect(adopted == full)
        #expect(adopted.retention?.retainedRestoreRootCount == nil)
        #expect(await receiver.coordinator.retainedRootBlocks().isEmpty)
        // The oldest root is beyond the tail, and it is held with its shard.
        let oldest = made[0]
        #expect(!pushed.retention!.retainedRestoreRoots.contains { $0.manifestID == oldest.manifestID })
        #expect(await receiver.store.manifestBlob(id: oldest.manifestID, projectUUID: projectUUID) != nil)
        #expect(await receiver.store.shard(id: oldest.shardID, projectUUID: projectUUID) != nil)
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

    @Test func theNextBoundedHeadCompletesFromTheReceiversOwnListWithoutPaging() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        try await extendRetainingLane(on: owner, to: 6, made: &made)
        let stream = RootsStream()
        let receiver = makeReceiver(root: root, source: owner, tail: 2, stream: stream)
        await receiver.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(stream.callCount == 1)

        // Two more checkpoints: within the tail, so the receiver's list plus the tail suffices.
        let next = try await extendRetainingLane(on: owner, to: 8, made: &made)
        await receiver.coordinator.reconcile(projectUUID: projectUUID, peers: ["owner"])
        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == next)
        #expect(stream.callCount == 1)
    }

    @Test func restoringARootBeyondTheTailFetchesItThroughTheStreamFirst() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 6, made: &made)
        let oldest = made[0]

        // A peer that cannot page leaves the restore unable to reach the old root, and no head
        // is made durable.
        let blocked = RootsStream()
        blocked.setServing(false)
        let refused = makeReceiver(
            root: root.appendingPathComponent("refused", isDirectory: true), source: owner,
            tail: 2, stream: blocked)
        await #expect(throws: HydrangeaBackfillError.retainedRootsUnavailable(worktreeKey)) {
            _ = try await refused.coordinator.prepareRestore(
                projectUUID: projectUUID, sessionID: "s1", manifestID: oldest.manifestID,
                candidates: ["owner"], progress: { _ in })
        }
        #expect(await refused.store.heads(projectUUID: projectUUID)[worktreeKey] == nil)

        let stream = RootsStream()
        let receiver = makeReceiver(root: root, source: owner, tail: 2, stream: stream)
        let result = try await receiver.coordinator.prepareRestore(
            projectUUID: projectUUID, sessionID: "s1", manifestID: oldest.manifestID,
            candidates: ["owner"], progress: { _ in })
        #expect(result == .ready(manifestID: oldest.manifestID))
        #expect(stream.callCount == 1)
        #expect(await receiver.store.heads(projectUUID: projectUUID)[worktreeKey] == full)
        #expect(await receiver.store.shard(id: oldest.shardID, projectUUID: projectUUID) != nil)
    }

    @Test func aPeerHoldsTheFullHeadByDigestAndAnOlderPeerOnlyItsTail() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 6, made: &made)
        let projectUUID = self.projectUUID
        let reports: [String: HydrangeaHead] = [
            // A capable peer holding the same list reports it bounded with count and digest.
            "capable": HydrangeaRetentionRoots.bounded(full, stateSummary: true, tail: 2),
            // An older peer stored the tail it was sent, with no count.
            "older": HydrangeaRetentionRoots.bounded(full, stateSummary: false, tail: 2),
        ]
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { peer, _ in reports[peer].map { [$0] } },
            fetchManifests: { _, _, _ in [:] }, fetchShards: { _, _, _ in [:] })
        let coordinator = HydrangeaSyncCoordinator(
            store: owner, keyProvider: { [key] _ in key }, transport: transport)
        let storedKey = HydrangeaStoredHeadKey(head: full)

        let confirmed = await coordinator.confirmedHoldersByLane(
            projectUUID: projectUUID, heads: [storedKey: full], among: ["capable", "older"])

        #expect(confirmed[storedKey] == ["capable"])
        #expect(
            await coordinator.durability(of: full, replicaSet: ["capable", "older"])
                == .reducedRedundancy(reason: "one replica holds it"))
    }

    // MARK: - Review follow-ups

    @Test func aNoCountTailIsCompatibleWithItsHeadButNotTheSameClaim() {
        let roots = Self.roots(200)
        let full = head(roots: roots).retention
        let bounded = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: true)
            .retention
        let tailOnly = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: false)
            .retention
        #expect(HydrangeaRetentionRoots.compatible(full, tailOnly))
        #expect(HydrangeaRetentionRoots.compatible(tailOnly, bounded))
        #expect(!HydrangeaRetentionRoots.equivalent(full, tailOnly))
        // A tail that is not the head's newest roots, an empty assertion, or a different head's
        // list is still a conflict.
        let otherTail = HydrangeaHeadRetention(retainedRestoreRoots: Array(roots.prefix(64)))
        #expect(!HydrangeaRetentionRoots.compatible(full, otherTail))
        #expect(!HydrangeaRetentionRoots.compatible(full, HydrangeaHeadRetention(retainedRestoreRoots: [])))
        #expect(!HydrangeaRetentionRoots.compatible(full, head(roots: Self.roots(201)).retention))
        #expect(!HydrangeaRetentionRoots.compatible(full, nil))
    }

    /// Finding 1: an older build that was sent the tail stores it and re-advertises it at the
    /// owner's position. Beside the full head that is neither a conflict nor a holder: restore
    /// selects the full head, and the tail-only peer does not confirm custody.
    @Test func aTailOnlyPeerBesideTheFullHeadIsNoConflictAndNoHolder() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        // Long enough that the real 64-root tail an older build re-advertises is a proper
        // suffix of the list (`isTail` accepts no other length).
        let full = try await extendRetainingLane(on: owner, to: 66, made: &made)
        let tailOnly = HydrangeaRetentionRoots.bounded(full, stateSummary: false)
        #expect(tailOnly.retention?.retainedRestoreRoots.count == 64)
        let projectUUID = self.projectUUID
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { peer, _ in
                peer == "owner"
                    ? Array(await owner.writerHeads(projectUUID: projectUUID).values)
                    : [tailOnly]
            },
            fetchManifests: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await owner.manifestBlob(id: id, projectUUID: project) }
                return result
            },
            fetchShards: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await owner.shard(id: id, projectUUID: project) }
                return result
            })
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("receiver", isDirectory: true),
            keyProvider: { [key] _ in key })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key }, transport: transport)

        let oldest = made[0]
        let result = try await coordinator.prepareRestore(
            projectUUID: projectUUID, sessionID: "s1", manifestID: oldest.manifestID,
            candidates: ["older", "owner"], progress: { _ in })

        #expect(result == .ready(manifestID: oldest.manifestID))
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == full)
        let storedKey = HydrangeaStoredHeadKey(head: full)
        let confirmed = await coordinator.confirmedHoldersByLane(
            projectUUID: projectUUID, heads: [storedKey: full], among: ["older", "owner"])
        #expect(confirmed[storedKey] == ["owner"])
    }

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

    private final class DigestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var lengths: [Int] = []
        func record(_ length: Int) { lock.withLock { lengths.append(length) } }
        func count(of length: Int) -> Int { lock.withLock { lengths.filter { $0 == length }.count } }
    }

    /// Finding 3: a long list is hashed once however often it is bounded, summarised or compared.
    @Test func boundingAndComparingASeventyThousandRootHeadHashesItOnce() {
        let full = head(roots: Self.roots(70_000))
        let counter = DigestCounter()
        HydrangeaRetentionRoots.$digestComputationObserver.withValue({ counter.record($0) }) {
            let first = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
            let second = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
            #expect(first == second)
            #expect(HydrangeaRetentionRoots.equivalent(full.retention, first.retention))
            #expect(HydrangeaRetentionRoots.equivalent(first.retention, full.retention))
            #expect(HydrangeaRetentionRoots.summary(full.retention)?.count == 70_000)
        }
        // The memo is process-wide, so a suite running in parallel can evict the entry between
        // two of these calls (once at most in practice): never once per call, which is eight.
        #expect((1...2).contains(counter.count(of: 70_000)))

        // A completed head keeps the buffer its digest was checked on, so comparing it is free.
        let completedCounter = DigestCounter()
        let bounded = HydrangeaRetentionRoots.bounded(full, stateSummary: true)
        HydrangeaRetentionRoots.$digestComputationObserver.withValue({ completedCounter.record($0) }) {
            let completed = HydrangeaRetentionRoots.expanded(
                bounded, roots: full.retention!.retainedRestoreRoots.map { $0 })  // a new buffer
            #expect(HydrangeaRetentionRoots.equivalent(completed?.retention, bounded.retention))
        }
        #expect((1...2).contains(completedCounter.count(of: 70_000)))
    }

    // MARK: - Final review follow-ups

    /// F6: the memo pins at most 128k roots' buffers, evicting least recently used lists first
    /// (the entry just computed always stays).
    @Test func theDigestMemoHoldsAtMostOneHundredTwentyEightThousandRoots() {
        let memo = HydrangeaRetentionRoots.DigestMemo()
        #expect(memo.maxRoots == 128 * 1_024)
        let first = Self.roots(70_000)
        let second = Self.roots(70_001)
        let counter = DigestCounter()
        HydrangeaRetentionRoots.$digestComputationObserver.withValue({ counter.record($0) }) {
            _ = memo.digest(first)
            _ = memo.digest(first)  // a hit
            #expect(counter.count(of: 70_000) == 1)
            _ = memo.digest(second)  // 140k roots in total: the older list goes
            _ = memo.digest(second)
            #expect(counter.count(of: 70_001) == 1)
            _ = memo.digest(first)
            #expect(counter.count(of: 70_000) == 2)
        }
    }

    /// F7: only the no-count list of exactly `headTailCount` roots is a head's tail. A suffix of
    /// any other length, such as an owner's list after a withdrawal at the same manifest, is some
    /// other claim, not a tail of the longer list that must lose to it.
    @Test func onlyASixtyFourRootNoCountSuffixIsATailOfAHead() {
        let roots = Self.roots(200)
        let full = head(roots: roots).retention!
        func suffix(_ count: Int) -> HydrangeaHeadRetention {
            HydrangeaHeadRetention(retainedRestoreRoots: Array(roots.suffix(count)))
        }
        #expect(HydrangeaRetentionRoots.isTail(suffix(64), of: full))
        #expect(HydrangeaRetentionRoots.compatible(full, suffix(64)))
        #expect(HydrangeaRetentionRoots.compatible(suffix(64), full))
        for length in [1, 2, 30, 63, 65, 90, 150, 199] {
            #expect(!HydrangeaRetentionRoots.isTail(suffix(length), of: full), "length \(length)")
            #expect(!HydrangeaRetentionRoots.compatible(full, suffix(length)), "length \(length)")
        }
        // The bounded form still counts: its tail is 64 roots and it is a stated-count claim.
        let bounded = HydrangeaRetentionRoots.bounded(head(roots: roots), stateSummary: true)
            .retention!
        #expect(HydrangeaRetentionRoots.compatible(full, bounded))
        #expect(!HydrangeaRetentionRoots.isTail(bounded, of: full))
    }

    /// F1: a member that adopted an older build's re-advertised 64-root tail at the owner's
    /// position upgrades to the full list when it arrives, though the position is no newer. The
    /// store accepts only that replacement: a shorter or different list at the position, or the
    /// tail over the full list again, is still stale.
    @Test func aMemberHoldingTheTailOnlyHeadUpgradesToTheFullListAtTheSamePosition() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = HydrangeaShardStore(
            root: root.appendingPathComponent("owner", isDirectory: true),
            keyProvider: { [key] _ in key })
        var made: [(manifestID: String, shardID: String)] = []
        let full = try await extendRetainingLane(on: owner, to: 66, made: &made)
        let tailOnly = HydrangeaRetentionRoots.bounded(full, stateSummary: false)
        #expect(tailOnly.retention?.retainedRestoreRoots.count == 64)
        #expect(tailOnly.retention?.retainedRestoreRootCount == nil)
        #expect(full.retention?.retainedRestoreRoots.count == 65)

        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("receiver", isDirectory: true),
            keyProvider: { [key] _ in key })
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { _, _ in nil },
            fetchManifests: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await owner.manifestBlob(id: id, projectUUID: project) }
                return result
            },
            fetchShards: { _, project, ids in
                var result: [String: Data] = [:]
                for id in ids { result[id] = await owner.shard(id: id, projectUUID: project) }
                return result
            })
        let coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [key] _ in key }, transport: transport)

        // An older build's member re-advertises the tail it stored; this member adopts it.
        await coordinator.observeHeadAdvanced(tailOnly, from: "older")
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == tailOnly)

        // At the same position, only a strict superset replaces it.
        let roots = full.retention!.retainedRestoreRoots
        let refusals: [[HydrangeaRetainedRestoreRoot]] = [
            Array(roots.suffix(30)), Array(roots.suffix(63)),
            // As long as the full list but with another newest root: not the stored tail's list.
            Array(roots.dropLast()) + [HydrangeaRetainedRestoreRoot(
                manifestID: Self.hex(7, salt: "other"), ownerGeneration: 1, snapshotSeq: 99,
                successorCheckpointManifestID: Self.hex(8, salt: "other"))],
        ]
        for refused in refusals {
            let other = HydrangeaHead(
                key: worktreeKey, manifestID: full.manifestID, ownerGeneration: full.ownerGeneration,
                snapshotSeq: full.snapshotSeq,
                retention: HydrangeaHeadRetention(retainedRestoreRoots: refused))
            await #expect(throws: HydrangeaStoreError.self) { try await store.advanceHead(other) }
        }
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == tailOnly)

        // The owner's full head arrives at the very same position: not behind, but worth a sync.
        await coordinator.observeHeadAdvanced(full, from: "owner")
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == full)
        #expect(await coordinator.retainedRootBlocks().isEmpty)

        // And it is one way: the tail never replaces the list it was cut from.
        await #expect(throws: HydrangeaStoreError.self) { try await store.advanceHead(tailOnly) }
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == full)
        await coordinator.observeHeadAdvanced(tailOnly, from: "older")
        #expect(await store.heads(projectUUID: projectUUID)[worktreeKey] == full)
    }
}
