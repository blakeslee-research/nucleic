import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B9 W2, cross-lane chunk dedupe (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.6): a
/// follower device keeps one chunk cache for every lane it follows, so the owner keeps one ledger
/// per device (`LaneFollowerChunks`) and a lane whose chunk another lane already carries to the
/// device sends a reference (`LaneBatch.chunkRefs`) instead of the bytes, and one the device acked
/// lately an acked reference (`ackedRefs`). The follower takes a referenced chunk from its shared
/// cache once it lands, and asks for it again, which gets the bytes, when its own wait runs out;
/// an acked one its cache lost it asks for at once.
@Suite("Lane chunk dedupe across lanes", .serialized)
struct LaneChunkDedupeTests {
    typealias Stream = LaneOpStreamTests
    static let peer = "mirror-mac"

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Stream.at
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    /// One owner lane over its own checkout, and the follower's replica of it.
    struct Lane {
        let subject: LaneSubject
        let repo: GitTestRepo
        var publisher: LanePublisher
        let replica: LaneReplica
    }

    struct Rig {
        var lanes: [Lane]
        let cache: LaneChunkCache
        let container: String
        let clock = Clock()
        let refs: Bool
        /// Per lane: the sealed bytes delivered, the chunk bytes those frames carried, and the
        /// references (of either kind) and acked references among them.
        var wireBytes: [Int]
        var chunkBytes: [Int]
        var refsDelivered: [Int]
        var ackedDelivered: [Int]

        func cleanup() {
            for lane in lanes { lane.repo.cleanup() }
            try? FileManager.default.removeItem(atPath: container)
        }

        mutating func attach(_ index: Int) -> [LaneFrame] {
            let replica = lanes[index].replica
            return lanes[index].publisher.attach(
                peer: LaneChunkDedupeTests.peer,
                request: LaneFollowRequest(
                    subject: lanes[index].subject, role: .mirror, ownerGeneration: 1,
                    cursor: replica.cursor, chunkRefs: refs),
                now: clock.now)
        }

        mutating func count(_ frame: LaneFrame, lane index: Int) {
            wireBytes[index] += frame.sealedOps?.count ?? 0
            guard let batch = frame.sealedOps.flatMap({
                try? Stream.sealer.open($0, keyGeneration: frame.keyGeneration)
            }) else { return }
            chunkBytes[index] += batch.chunks.values.reduce(0) { $0 + $1.count }
            refsDelivered[index] += batch.chunkRefs.count + batch.ackedRefs.count
            ackedDelivered[index] += batch.ackedRefs.count
        }

        func converged(_ index: Int) -> Bool {
            let lane = lanes[index]
            guard lane.replica.cursor != nil, lane.replica.treeID == lane.publisher.treeID else {
                return false
            }
            for (path, entry) in lane.publisher.capturer.entries where entry.kind == .file {
                let owner = FileManager.default.contents(atPath: lane.repo.root + "/" + path)
                let follower = FileManager.default.contents(
                    atPath: lane.replica.treeRoot.appendingPathComponent(path).path)
                if owner != follower { return false }
            }
            return true
        }
    }

    /// The same files in every lane's checkout (and each `GitTestRepo`'s own README).
    static let shared: [String: Data] = [
        "data.bin": Stream.noise(512 * 1024, seed: 9),
        "notes/a.txt": Data("shared notes\n".utf8),
    ]

    /// `count` lanes over checkouts holding `files`, served by one owner whose publishers share
    /// `ledger`, to one follower device whose replicas share one chunk cache. `refs`: the follower
    /// says it takes chunk references.
    static func rig(
        lanes count: Int, ledger: LaneFollowerChunks?, refs: Bool = true,
        files: [String: Data] = shared
    ) async throws -> Rig {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lane-dedupe-\(UUID().uuidString)")
        let base = URL(fileURLWithPath: container)
        let cache = LaneChunkCache(directory: base.appendingPathComponent("chunks"))
        var lanes: [Lane] = []
        for index in 0..<count {
            let repo = try await GitTestRepo()
            for (path, data) in files {
                let url = URL(fileURLWithPath: repo.root).appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
            let subject = LaneSubject.session(sessionID: SessionID(rawValue: "dedupe-\(index)"))
            var publisher = LanePublisher(
                subject: subject, writerDeviceID: "owner", ownerGeneration: 1,
                sealer: Stream.sealer, capturer: LaneCapturer(root: repo.root, key: Stream.key),
                log: LaneOpLog(epoch: 200 + UInt64(index)))
            publisher.seed(await LaneCapturer.list(root: repo.root))
            publisher.sharedChunks = ledger
            let root = base.appendingPathComponent("lane-\(index)")
            let replica = LaneReplica(
                subject: subject, treeRoot: root.appendingPathComponent("tree"),
                stateRoot: root.appendingPathComponent("state"), cache: cache)
            lanes.append(Lane(subject: subject, repo: repo, publisher: publisher, replica: replica))
        }
        let rig = Rig(
            lanes: lanes, cache: cache, container: container, refs: refs,
            wireBytes: Array(repeating: 0, count: count),
            chunkBytes: Array(repeating: 0, count: count),
            refsDelivered: Array(repeating: 0, count: count),
            ackedDelivered: Array(repeating: 0, count: count))
        let clock = rig.clock
        for lane in rig.lanes { lane.replica.now = { clock.now } }
        return rig
    }

    /// Delivers what is in flight, lane by lane in `order`, as the node does: a replica takes its
    /// frames, and the replicas waiting on chunks a frame landed drain again; every ack goes back to
    /// its publisher, whose answer is in flight the next round. `drop` loses a frame on the way.
    /// Returns once nothing is in flight.
    static func run(
        _ rig: inout Rig, _ start: [[LaneFrame]], order: [Int]? = nil,
        drop: (Int, LaneFrame) -> Bool = { _, _ in false }, rounds: Int = 400
    ) {
        var inFlight = start
        for _ in 0..<rounds {
            guard inFlight.contains(where: { !$0.isEmpty }) else { return }
            var acks: [[LaneAck]] = Array(repeating: [], count: rig.lanes.count)
            var reattach = Set<Int>()
            for index in order ?? Array(rig.lanes.indices) {
                for frame in inFlight[index] where !drop(index, frame) {
                    rig.count(frame, lane: index)
                    let receipt = rig.lanes[index].replica.receive(frame, sealer: Stream.sealer)
                    if let ack = receipt.ack { acks[index].append(ack) }
                    if receipt.reattach {
                        if receipt.resetRequired { rig.lanes[index].replica.dropCursor() }
                        reattach.insert(index)
                    }
                    for other in rig.lanes.indices where other != index {
                        if let ack = rig.lanes[other].replica.resume(landed: receipt.landedChunks)?.ack {
                            acks[other].append(ack)
                        }
                    }
                }
                inFlight[index] = []
            }
            for index in rig.lanes.indices {
                for ack in acks[index] {
                    inFlight[index] += rig.lanes[index].publisher.receive(
                        ack, from: peer, now: rig.clock.now)
                }
                if reattach.contains(index) { inFlight[index] += rig.attach(index) }
            }
        }
    }

    /// The lanes' cold attaches, all in flight together.
    static func attachAll(_ rig: inout Rig) -> [[LaneFrame]] {
        rig.lanes.indices.map { rig.attach($0) }
    }

    // MARK: - Dedupe

    @Test func twoLanesToOnePeerSendASharedChunkOnce() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 2, ledger: ledger)
        defer { rig.cleanup() }

        // Both lanes attach cold, both replicas take their listing before any chunk is here and
        // name every chunk missing; lane 0's ask reaches the owner first.
        let start = Self.attachAll(&rig)
        Self.run(&rig, start)

        #expect(rig.converged(0))
        #expect(rig.converged(1))
        let fileBytes = Self.shared.values.reduce(0) { $0 + $1.count }
        // Lane 0 carried every shared chunk once; lane 1 referenced them and carried no bytes.
        #expect(rig.chunkBytes[0] >= fileBytes)
        #expect(rig.chunkBytes[1] == 0)
        #expect(rig.refsDelivered[1] > 0)
        let one = rig.lanes[1].publisher.stats
        #expect(one.chunksDeduped == rig.refsDelivered[1])
        // Bytes estimated from each file's share per chunk: within a few of the files' bytes.
        #expect(one.bytesDeduped > fileBytes * 9 / 10)
        #expect(one.chunksSent == 0)
        #expect(rig.lanes[0].publisher.stats.chunksDeduped == 0)
        // The follower resolved every reference from its shared cache, and asked for none again.
        #expect(rig.lanes[1].replica.chunkRefsReceived == rig.refsDelivered[1])
        #expect(rig.lanes[1].replica.chunkRefsResolved == rig.refsDelivered[1])
        #expect(rig.lanes[1].replica.chunkRefsExpired == 0)
        #expect(!rig.lanes[1].replica.isAwaitingChunks)
        // The node drains the per-peer tally for its summary line.
        let drained = rig.lanes[1].publisher.drainDedupe()
        #expect(drained[Self.peer]?.chunks == one.chunksDeduped)
        #expect(drained[Self.peer]?.bytes == one.bytesDeduped)
        #expect(rig.lanes[1].publisher.drainDedupe().isEmpty)
    }

    @Test func anAckedChunkTheCacheLostIsAskedForAtOnce() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 4, ledger: ledger)
        defer { rig.cleanup() }
        // Lane 0 converges alone: the device acked its chunks.
        let first = rig.attach(0)
        Self.run(&rig, [first, [], [], []])
        #expect(rig.converged(0))
        #expect(ledger.counts(peer: Self.peer).acked > 0)
        // The device's cache loses them. Lane 2 takes its listing and asks for every chunk; its
        // ask is held back on the way.
        Self.evict(&rig)
        var held: [LaneAck] = []
        for frame in rig.attach(2) {
            rig.count(frame, lane: 2)
            if let ack = rig.lanes[2].replica.receive(frame, sealer: Stream.sealer).ack {
                held.append(ack)
            }
        }
        #expect(!(held.last?.missingChunks.isEmpty ?? true))
        // Lane 1 asks within the window: taken for an ask that crossed lane 0's ack, it gets
        // acked references. Its cache lacks them, so it asks again at once (no wait), and gets the
        // bytes in the same exchange: no clock moves.
        let second = rig.attach(1)
        Self.run(&rig, [[], second, [], []])
        #expect(rig.ackedDelivered[1] > 0)
        #expect(rig.converged(1))
        #expect(rig.chunkBytes[1] >= Self.shared["data.bin"]!.count)
        #expect(!rig.lanes[1].replica.isAwaitingChunks)
        #expect(rig.lanes[1].replica.chunkRefsExpired == rig.ackedDelivered[1])
        // Lane 2's ask, made while the cache lacked them, arrives now: acked references, which the
        // cache holds again, so they resolve there and no byte travels.
        var answer: [LaneFrame] = []
        for ack in held {
            answer += rig.lanes[2].publisher.receive(ack, from: Self.peer, now: rig.clock.now)
        }
        Self.run(&rig, [[], [], answer, []])
        #expect(rig.converged(2))
        #expect(rig.ackedDelivered[2] > 0)
        #expect(rig.chunkBytes[2] == 0)
        #expect(rig.lanes[2].replica.chunkRefsResolved == rig.refsDelivered[2])
        #expect(rig.lanes[2].replica.chunkRefsExpired == 0)
        // Past the window an ack is no reference: lane 3 gets the bytes at once.
        Self.evict(&rig)
        rig.clock.advance(LaneFollowerChunks.recentAckWindow + 1)
        let fourth = rig.attach(3)
        Self.run(&rig, [[], [], [], fourth])
        #expect(rig.converged(3))
        #expect(rig.refsDelivered[3] == 0)
        #expect(rig.chunkBytes[3] >= Self.shared["data.bin"]!.count)
    }

    /// The device's cache loses every chunk of the shared files.
    static func evict(_ rig: inout Rig) {
        for id in rig.lanes[0].publisher.capturer.entries.values.flatMap({ $0.chunks ?? [] }) {
            rig.cache.remove(id)
        }
    }

    // MARK: - The ledger

}
