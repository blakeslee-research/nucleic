import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B5 phase 3, the sealed per-file op stream: the batch codec and its seal, the capturer's
/// minimal ops and content-defined chunks, the op ring, and an owner's publisher driving a
/// follower's replica through resets, cursor resumes, missing chunks and step fences, all against
/// real git trees on disk.
@Suite("Lane op stream", .serialized)
struct LaneOpStreamTests {
    static let key = HydrangeaLaneKey(projectKey: try! .init(bytes: Data(repeating: 7, count: 32)))
    static let sealer = LaneSealer(key: key)
    static let subject = LaneSubject.session(sessionID: SessionID(rawValue: "lane-session"))
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    /// Deterministic incompressible bytes (SplitMix64), so content-defined cuts land as on real
    /// data.
    static func noise(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        var data = Data(capacity: count)
        while data.count < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            withUnsafeBytes(of: z) { data.append(contentsOf: $0) }
        }
        return data.prefix(count)
    }

    struct Pair {
        let repo: GitTestRepo
        var publisher: LanePublisher
        let replica: LaneReplica
        let laneRoot: URL

        func file(_ path: String) -> Data? {
            FileManager.default.contents(atPath: laneRoot.appendingPathComponent(path).path)
        }
    }

    static func pair(
        ringOps: Int = LaneOpLog.defaultMaxOps, cacheBytes: Int = LaneChunkCache.defaultMaxBytes,
        setUp: (GitTestRepo) throws -> Void = { _ in }
    ) async throws -> Pair {
        let repo = try await GitTestRepo()
        try setUp(repo)
        let laneBase = URL(fileURLWithPath: repo.container).appendingPathComponent("standby")
        var publisher = LanePublisher(
            subject: subject, writerDeviceID: "owner", ownerGeneration: 1, sealer: sealer,
            capturer: LaneCapturer(root: repo.root, key: key),
            log: LaneOpLog(epoch: 100, maxOps: ringOps))
        publisher.seed(await LaneCapturer.list(root: repo.root))
        let replica = LaneReplica(
            subject: subject, treeRoot: laneBase.appendingPathComponent("tree"),
            stateRoot: laneBase.appendingPathComponent("state"),
            cache: LaneChunkCache(
                directory: laneBase.appendingPathComponent("chunks"), maxBytes: cacheBytes))
        return Pair(
            repo: repo, publisher: publisher, replica: replica,
            laneRoot: laneBase.appendingPathComponent("tree"))
    }

    /// Delivers `frames` to the replica in order, feeding acks and re-attaches back to the
    /// publisher, until nothing is left in flight.
    @discardableResult
    static func pump(_ frames: [LaneFrame], _ pair: inout Pair, peer: String = "standby")
        -> [LaneReceipt]
    {
        var queue = frames
        var receipts: [LaneReceipt] = []
        var guardrail = 0
        while !queue.isEmpty, guardrail < 1_000 {
            guardrail += 1
            let frame = queue.removeFirst()
            let receipt = pair.replica.receive(frame, sealer: sealer)
            receipts.append(receipt)
            if let ack = receipt.ack {
                queue += pair.publisher.receive(ack, from: peer, now: at)
            }
            if receipt.reattach {
                if receipt.resetRequired { pair.replica.dropCursor() }
                queue += pair.publisher.attach(
                    peer: peer, request: request(cursor: pair.replica.cursor), now: at)
            }
        }
        return receipts
    }

    static func request(cursor: LaneCursor?) -> LaneFollowRequest {
        LaneFollowRequest(
            subject: subject, role: .standby, ownerGeneration: 1, cursor: cursor,
            wantsCheckpoints: true)
    }

    static func publish(_ pair: inout Pair, scope: Set<String>? = nil) async -> [LaneFrame] {
        let listing = await LaneCapturer.list(root: pair.repo.root, scope: scope)
        return pair.publisher.publish(listing, now: at)["standby"] ?? []
    }

    /// The lane's files as the follower holds them equal the owner's tree, byte for byte.
    static func expectSameTree(_ pair: Pair, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(pair.replica.treeID == pair.publisher.treeID, sourceLocation: sourceLocation)
        for (path, entry) in pair.publisher.capturer.entries where entry.kind == .file {
            let owner = FileManager.default.contents(atPath: pair.repo.root + "/" + path)
            #expect(pair.file(path) == owner, "\(path)", sourceLocation: sourceLocation)
        }
    }

    // MARK: - Codec and seal

    @Test func aBatchRoundTripsOpsChunksAndASnapshotPart() throws {
        let batch = LaneBatch(
            ops: [
                LaneOpRecord(opSeq: 1, op: .write(
                    path: "a.txt", executable: true, size: 3, digest: "d", chunks: ["c1"])),
                LaneOpRecord(opSeq: 2, op: .symlink(path: "l", target: "a.txt")),
                LaneOpRecord(opSeq: 3, op: .rename(from: "a.txt", to: "b.txt")),
                LaneOpRecord(opSeq: 4, op: .delete(path: "gone")),
                LaneOpRecord(opSeq: 5, op: .base(commit: "abc")),
                LaneOpRecord(opSeq: 6, op: .nativeAppend(
                    backendSessionID: "b", relativePath: "x.jsonl", offset: 9, bytes: Data([1, 2]))),
                LaneOpRecord(opSeq: 7, op: .nativeReset(backendSessionID: "b", relativePath: "x.jsonl")),
                LaneOpRecord(opSeq: 8, op: .write(
                    path: "huge", executable: false, size: 1 << 40, digest: "h", chunks: nil)),
            ],
            chunks: ["c1": Data("abc".utf8), "c2": Data()],
            snapshot: LaneSnapshotPart(
                entries: ["a.txt": LaneEntry(kind: .file, size: 3, digest: "d", chunks: ["c1"])],
                base: "abc", part: 0, last: true, treeID: "t"),
            treeID: "t")
        let decoded = try LaneBatch.decode(try batch.encoded())
        #expect(decoded == batch)
        #expect(decoded.opSeqRange == 1...8)
        #expect(throws: LaneBatchError.malformed) { try LaneBatch.decode(Data([0, 0])) }
    }

    @Test func aSealedBatchOpensOnlyUnderItsKeyAndGeneration() throws {
        let batch = LaneBatch(ops: [LaneOpRecord(opSeq: 1, op: .delete(path: "x"))])
        let sealed = try Self.sealer.seal(batch)
        #expect(try Self.sealer.open(sealed, keyGeneration: nil) == batch)
        // The frame says generation 2; this end holds generation 1.
        #expect(throws: LaneBatchError.keyGeneration(frame: 2, held: 1)) {
            try Self.sealer.open(sealed, keyGeneration: 2)
        }
        // Another project's key cannot open it at all.
        let other = LaneSealer(key: HydrangeaLaneKey(projectKey: .random()))
        #expect(throws: (any Error).self) { try other.open(sealed, keyGeneration: nil) }
        // A chunk ID is keyed: the same bytes name a different chunk under another key.
        #expect(Self.key.chunkID(Data("x".utf8)) != other.key.chunkID(Data("x".utf8)))
        #expect(Self.sealer.wireKeyGeneration == nil)
        let rotated = LaneSealer(key: HydrangeaLaneKey(projectKey: .random(), generation: 3))
        #expect(rotated.wireKeyGeneration == 3)
    }

    // MARK: - Capture

    // MARK: - The ring

    @Test func theRingEvictsAtItsLimitsAndAResetStartsANewEpoch() {
        var log = LaneOpLog(epoch: 7, maxOps: 3, maxChunkBytes: 256)
        log.append([.delete(path: "a"), .delete(path: "b")])
        #expect(log.lastOpSeq == 2)
        #expect(log.canReplay(from: LaneCursor(epoch: 7, opSeq: 0)))
        log.append([.delete(path: "c"), .delete(path: "d")])
        // Four ops in a three-op ring: op 1 is gone, so cursor 0 must reset.
        #expect(log.firstRetainedOpSeq == 2)
        #expect(!log.canReplay(from: LaneCursor(epoch: 7, opSeq: 0)))
        #expect(log.records(after: 1)?.map(\.opSeq) == [2, 3, 4])
        #expect(!log.canReplay(from: LaneCursor(epoch: 6, opSeq: 4)))
        #expect(!log.canReplay(from: nil))
        // The byte budget evicts too (it counts every payload byte plus op metadata), and the chunk rides with the op that brought it.
        log.append(
            [.write(path: "w", executable: false, size: 12, digest: "d", chunks: ["k"])],
            newChunks: ["k": Data(count: 12)])
        #expect(log.chunk("k")?.count == 12)
        #expect(log.firstRetainedOpSeq == 5)
        log.reset(epoch: 8)
        #expect(log.cursor == LaneCursor(epoch: 8, opSeq: 0))
        #expect(log.chunk("k") == nil)
    }

    // MARK: - Follow: reset, ops, cursor

    @Test func aShortGapResumesByCursorAndALongOneResets() async throws {
        var pair = try await Self.pair(ringOps: 4) { repo in try repo.write("f.txt", "0\n") }
        defer { pair.repo.cleanup() }
        Self.pump(pair.publisher.attach(peer: "standby", request: Self.request(cursor: nil), now: Self.at), &pair)

        // A short partition: two ops go nowhere, then the follower re-attaches from its cursor.
        pair.publisher.detach(peer: "standby")
        try pair.repo.write("f.txt", "1\n")
        _ = await Self.publish(&pair)
        try pair.repo.write("g.txt", "g\n")
        _ = await Self.publish(&pair)
        let resumed = Self.pump(
            pair.publisher.attach(
                peer: "standby", request: Self.request(cursor: pair.replica.cursor), now: Self.at),
            &pair)
        #expect(pair.publisher.stats.cursorResumes == 1)
        #expect(pair.publisher.stats.resets == 1)
        #expect(!resumed.contains { $0.completedReset })
        Self.expectSameTree(pair)

        // A long one: more ops than the ring holds, so the cursor fell out of it.
        pair.publisher.detach(peer: "standby")
        for round in 0..<6 {
            try pair.repo.write("f.txt", "round \(round)\n")
            _ = await Self.publish(&pair)
        }
        let reset = Self.pump(
            pair.publisher.attach(
                peer: "standby", request: Self.request(cursor: pair.replica.cursor), now: Self.at),
            &pair)
        #expect(pair.publisher.stats.resets == 2)
        #expect(reset.contains { $0.completedReset })
        Self.expectSameTree(pair)
    }

    // MARK: - Fences

    @Test func aFenceIsAcceptedOnlyAfterItsOpsAndDriftForcesAReset() async throws {
        var pair = try await Self.pair { repo in try repo.write("step.txt", "0\n") }
        defer { pair.repo.cleanup() }
        Self.pump(pair.publisher.attach(peer: "standby", request: Self.request(cursor: nil), now: Self.at), &pair)

        try pair.repo.write("step.txt", "1\n")
        let ops = await Self.publish(&pair)
        let fence = pair.publisher.fence(
            stepIndex: 1, transcriptSeq: 42, checkpoint: nil, nativeCut: nil, now: Self.at)["standby"]!
        // The fence arriving before its ops is held, not accepted.
        let early = pair.replica.receive(fence[0], sealer: Self.sealer)
        #expect(early.accepted == nil)
        let receipts = Self.pump(ops, &pair)
        let accepted = receipts.compactMap(\.accepted).first
        #expect(accepted?.laneOpSeq == pair.publisher.cursor.opSeq)
        #expect(accepted?.transcriptSeq == 42)
        #expect(accepted?.stepIndex == nil)
        #expect(pair.replica.state.checkpoint?.laneOpSeq == pair.publisher.cursor.opSeq)

        // A fence whose tree ID differs from the follower's lane is drift: reset, not accept.
        let drifted = LaneFrame(
            subject: Self.subject, epoch: 100, frameSeq: 99, ownerGeneration: 1,
            sealedOps: try Self.sealer.seal(LaneBatch(treeID: "lane-tree:not-this-one")),
            checkpointLaneOpSeq: pair.publisher.cursor.opSeq)
        let receipt = pair.replica.receive(drifted, sealer: Self.sealer)
        #expect(receipt.reattach && receipt.resetRequired)
        #expect(receipt.accepted == nil)
    }

    // MARK: - Frame cap

    @Test func pathsThatCouldEscapeTheLaneAreRefused() {
        let root = URL(fileURLWithPath: "/tmp/lane")
        #expect(LaneReplica.contained("a/b.txt", in: root)?.path == "/tmp/lane/a/b.txt")
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "a//b", ".git/config", "a/.git/x", "./a"] {
            #expect(LaneReplica.contained(bad, in: root) == nil, "\(bad)")
        }
    }

    // MARK: - B5 (D14): a parked edit is not carried by the restart's reset

}
