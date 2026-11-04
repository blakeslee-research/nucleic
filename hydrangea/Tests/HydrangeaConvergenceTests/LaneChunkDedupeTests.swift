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

    /// Lets every lane whose wait on a reference ran out ask for itself, and runs the answers.
    static func expireWaits(_ rig: inout Rig) {
        rig.clock.advance(LaneReplica.chunkRefWait + 1)
        var inFlight: [[LaneFrame]] = Array(repeating: [], count: rig.lanes.count)
        for index in rig.lanes.indices {
            guard let ack = rig.lanes[index].replica.resume()?.ack else { continue }
            inFlight[index] = rig.lanes[index].publisher.receive(ack, from: peer, now: rig.clock.now)
        }
        run(&rig, inFlight)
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

    @Test func withoutTheLedgerEveryLaneSendsItsOwnCopy() async throws {
        // Before W2 (no shared ledger), or a follower that takes no references: per lane dedupe
        // only, so both lanes carry every chunk.
        for (ledger, refs) in [(nil, true), (LaneFollowerChunks(), false)] as [(LaneFollowerChunks?, Bool)] {
            var rig = try await Self.rig(lanes: 2, ledger: ledger, refs: refs)
            defer { rig.cleanup() }
            let start = Self.attachAll(&rig)
            Self.run(&rig, start)
            #expect(rig.converged(0))
            #expect(rig.converged(1))
            #expect(rig.chunkBytes[1] == rig.chunkBytes[0])
            #expect(rig.refsDelivered == [0, 0])
            #expect(rig.lanes[1].publisher.stats.chunksDeduped == 0)
        }
    }

    @Test func aReferenceThatLandsFirstWaitsForTheChunk() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 2, ledger: ledger)
        defer { rig.cleanup() }
        // The listings go out and come back as asks; lane 0 claims the chunks first.
        var inFlight = Self.attachAll(&rig)
        var acks: [[LaneAck]] = [[], []]
        for index in 0..<2 {
            for frame in inFlight[index] {
                rig.count(frame, lane: index)
                if let ack = rig.lanes[index].replica.receive(frame, sealer: Stream.sealer).ack {
                    acks[index].append(ack)
                }
            }
        }
        #expect(acks.allSatisfy { !($0.last?.missingChunks.isEmpty ?? true) })
        inFlight = [[], []]
        for index in 0..<2 {
            for ack in acks[index] {
                inFlight[index] += rig.lanes[index].publisher.receive(
                    ack, from: Self.peer, now: rig.clock.now)
            }
        }
        // Lane 1's reference reaches the follower before lane 0's bytes: it waits, and acks
        // nothing meanwhile (an ack naming no chunk would tell the owner the reset applied).
        var waited: LaneReceipt?
        for frame in inFlight[1] {
            rig.count(frame, lane: 1)
            waited = rig.lanes[1].replica.receive(frame, sealer: Stream.sealer)
        }
        #expect(rig.refsDelivered[1] > 0)
        #expect(rig.chunkBytes[1] == 0)
        #expect(rig.lanes[1].replica.isAwaitingChunks)
        #expect(waited?.ack == nil)
        #expect(rig.lanes[1].publisher.followers[Self.peer]?.resetOpSeq != nil)
        // Lane 0's bytes land: lane 1 takes them from the shared cache and completes.
        Self.run(&rig, [inFlight[0], []])
        #expect(rig.converged(0))
        #expect(rig.converged(1))
        #expect(rig.chunkBytes[1] == 0)
        #expect(rig.lanes[1].replica.chunkRefsExpired == 0)
        #expect(rig.lanes[1].publisher.followers[Self.peer]?.resetOpSeq == nil)
    }

    @Test func aReferenceWhoseChunkNeverLandsWaitsThenAsks() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 2, ledger: ledger)
        defer { rig.cleanup() }
        // Lane 0's chunk frames are lost on the way: lane 1 referenced them and waits.
        let start = Self.attachAll(&rig)
        Self.run(&rig, start) { index, frame in
            index == 0 && frame.reset == nil && frame.sealedOps != nil
        }
        #expect(!rig.converged(1))
        #expect(rig.lanes[1].replica.isAwaitingChunks)
        #expect(rig.chunkBytes[1] == 0)
        // Inside the wait nothing changes.
        rig.clock.advance(LaneReplica.chunkRefWait / 2)
        #expect(rig.lanes[1].replica.resume() == nil)
        // The wait runs out with nothing landing: lane 1 asks again and its owner sends the bytes.
        Self.expireWaits(&rig)
        #expect(rig.converged(1))
        #expect(rig.lanes[1].replica.chunkRefsExpired > 0)
        #expect(rig.chunkBytes[1] >= Self.shared["data.bin"]!.count)
        #expect(!rig.lanes[1].replica.isAwaitingChunks)
    }

    @Test func eachReferenceWaitsOnItsOwnClock() async throws {
        // A reference's wait is its own: chunks that land meanwhile lengthen no other's. One lane
        // whose every chunk another lane (one that never sends them) claimed first.
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 1, ledger: ledger)
        defer { rig.cleanup() }
        let other = LaneSubject.session(sessionID: SessionID(rawValue: "dedupe-other"))
        let ids = Array(Set(rig.lanes[0].publisher.capturer.entries.values.flatMap {
            $0.chunks ?? []
        })).sorted()
        #expect(ids.count >= 2)
        for id in ids {
            #expect(ledger.claim(id, peer: Self.peer, lane: other, role: .mirror, now: rig.clock.now))
        }
        // The listing comes, the replica asks for every chunk, and the answer is all references.
        var inFlight = [rig.attach(0)]
        var asks: [LaneAck] = []
        for frame in inFlight[0] {
            if let ack = rig.lanes[0].replica.receive(frame, sealer: Stream.sealer).ack {
                asks.append(ack)
            }
        }
        inFlight = [asks.flatMap {
            rig.lanes[0].publisher.receive($0, from: Self.peer, now: rig.clock.now)
        }]
        for frame in inFlight[0] {
            rig.count(frame, lane: 0)
            #expect(rig.lanes[0].replica.receive(frame, sealer: Stream.sealer).ack == nil)
        }
        #expect(rig.refsDelivered[0] == ids.count)
        #expect(rig.lanes[0].replica.isAwaitingChunks)
        // Halfway through the wait one chunk lands through the other lane: the reset still waits
        // on the rest, whose waits it does not lengthen.
        rig.clock.advance(LaneReplica.chunkRefWait / 2)
        let first = try #require(ids.first)
        rig.cache.put(first, try #require(rig.lanes[0].publisher.capturer.chunkBytes(first)))
        #expect(rig.lanes[0].replica.resume(landed: [first]) == nil)
        #expect(rig.lanes[0].replica.chunkRefsResolved == 1)
        // The rest run out on their first clock, and are asked for, not the one that landed.
        rig.clock.advance(LaneReplica.chunkRefWait / 2 + 1)
        let asked = try #require(rig.lanes[0].replica.resume()?.ack)
        #expect(asked.missingChunks == Array(ids.dropFirst()))
        #expect(rig.lanes[0].replica.chunkRefsExpired == ids.count - 1)
        #expect(!rig.lanes[0].replica.isAwaitingChunks)
        // Asked again after a reference, the bytes come.
        let answer = rig.lanes[0].publisher.receive(asked, from: Self.peer, now: rig.clock.now)
        Self.run(&rig, [answer])
        #expect(rig.converged(0))
        #expect(rig.chunkBytes[0] > 0)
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

    @Test func aLaneThatAttachesAgainGivesUpWhatItHadInFlight() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 2, ledger: ledger)
        defer { rig.cleanup() }
        // Lane 0 claims the chunks (its ask is answered) but its frames are never delivered.
        var inFlight = Self.attachAll(&rig)
        var asks: [LaneAck] = []
        for frame in inFlight[0] {
            if let ack = rig.lanes[0].replica.receive(frame, sealer: Stream.sealer).ack { asks.append(ack) }
        }
        for ack in asks { _ = rig.lanes[0].publisher.receive(ack, from: Self.peer, now: rig.clock.now) }
        #expect(ledger.counts(peer: Self.peer).inFlight + ledger.counts(peer: Self.peer).claimed > 0)
        // Its follower attaches again (the outbox that held them is gone): nothing of it is coming.
        rig.lanes[0].replica.dropCursor()
        _ = rig.attach(0)
        #expect(ledger.counts(peer: Self.peer).inFlight == 0)
        #expect(ledger.counts(peer: Self.peer).claimed == 0)
        // Lane 1 now carries the bytes itself.
        inFlight[0] = []
        Self.run(&rig, inFlight)
        #expect(rig.converged(1))
        #expect(rig.refsDelivered[1] == 0)
        #expect(rig.chunkBytes[1] >= Self.shared["data.bin"]!.count)
    }

    @Test func chunksRidingWithOpsAreReferencedToo() async throws {
        let ledger = LaneFollowerChunks()
        var rig = try await Self.rig(lanes: 2, ledger: ledger)
        defer { rig.cleanup() }
        let start = Self.attachAll(&rig)
        Self.run(&rig, start)
        #expect(rig.converged(0) && rig.converged(1))
        // Both checkouts gain the same new file in the same instant: lane 0's capture carries
        // its bytes, lane 1's op references them.
        let fresh = Stream.noise(200 * 1024, seed: 77)
        var inFlight: [[LaneFrame]] = [[], []]
        for index in 0..<2 {
            try fresh.write(to: URL(fileURLWithPath: rig.lanes[index].repo.root)
                .appendingPathComponent("fresh.bin"))
            inFlight[index] = rig.lanes[index].publisher.publish(
                await LaneCapturer.list(root: rig.lanes[index].repo.root), now: rig.clock.now
            )[Self.peer] ?? []
        }
        let before = (rig.chunkBytes[1], rig.refsDelivered[1])
        Self.run(&rig, inFlight)
        #expect(rig.converged(0) && rig.converged(1))
        #expect(rig.chunkBytes[1] == before.0)
        #expect(rig.refsDelivered[1] > before.1)
    }

    // MARK: - The ledger

    @Test func theLedgerTracksClaimsFramesAndAcksPerDevice() {
        let ledger = LaneFollowerChunks()
        let one = LaneSubject.session(sessionID: SessionID(rawValue: "one"))
        let two = LaneSubject.session(sessionID: SessionID(rawValue: "two"))
        let at = Stream.at
        #expect(ledger.claim("c1", peer: "p", lane: one, role: .mirror, now: at))
        #expect(!ledger.claim("c1", peer: "p", lane: two, role: .mirror, now: at))
        #expect(ledger.reference("c1", peer: "p", lane: two, role: .mirror, now: at) == .carried)
        #expect(!ledger.carriedElsewhere("c1", peer: "p", lane: one, role: .mirror, now: at))
        // Another device's ledger is its own.
        #expect(!ledger.carriedElsewhere("c1", peer: "q", lane: two, role: .mirror, now: at))
        // A second ask after a reference takes it over.
        #expect(ledger.claim("c1", peer: "p", lane: two, role: .mirror, now: at, force: true))
        #expect(ledger.holder("c1", peer: "p")?.lane == two)
        ledger.sent(["c1"], peer: "p", lane: two, role: .mirror, frameSeq: 4)
        #expect(ledger.holder("c1", peer: "p")?.state == .inFlight(frameSeq: 4))
        ledger.acked(peer: "p", lane: two, through: 3, now: at)
        #expect(ledger.holder("c1", peer: "p")?.state == .inFlight(frameSeq: 4))
        ledger.acked(peer: "p", lane: two, through: 4, now: at)
        #expect(ledger.holder("c1", peer: "p")?.state == .acked(at: at))
        // Acks outlive the stream that carried them; claims and frames in flight do not.
        ledger.claim("c2", peer: "p", lane: two, role: .mirror, now: at)
        ledger.sent(["c3"], peer: "p", lane: two, role: .mirror, frameSeq: 5)
        ledger.forget(peer: "p", lane: two)
        #expect(ledger.holder("c2", peer: "p") == nil)
        #expect(ledger.holder("c3", peer: "p") == nil)
        #expect(ledger.holder("c1", peer: "p")?.state == .acked(at: at))
        // A recent ack is an acked reference for another lane; an old one is none.
        #expect(ledger.reference("c1", peer: "p", lane: one, role: .mirror, now: at) == .acked)
        let later = at.addingTimeInterval(LaneFollowerChunks.recentAckWindow + 1)
        #expect(!ledger.carriedElsewhere("c1", peer: "p", lane: one, role: .mirror, now: later))
        #expect(ledger.claim("c1", peer: "p", lane: one, role: .mirror, now: later))
        // Released claims and a gone device leave nothing.
        ledger.releaseClaims(peer: "p", lane: one)
        #expect(ledger.holder("c1", peer: "p") == nil)
        ledger.claim("c4", peer: "p", lane: one, role: .mirror, now: at)
        ledger.forget(peer: "p")
        let left = ledger.counts(peer: "p")
        #expect(left.claimed == 0 && left.inFlight == 0 && left.acked == 0)
    }

    @Test func aBatchCarriesItsReferencesOnlyWhenItHasAny() throws {
        let plain = LaneBatch(chunks: ["aa": Data([1, 2])])
        let encoded = try plain.encoded()
        #expect(!String(decoding: encoded, as: UTF8.self).contains("\"refs\""))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("\"acked\""))
        #expect(try LaneBatch.decode(encoded) == plain)
        let referenced = LaneBatch(
            chunks: ["aa": Data([1, 2])], chunkRefs: ["bb", "cc"], ackedRefs: ["dd"])
        let withRefs = try referenced.encoded()
        let header = String(decoding: withRefs, as: UTF8.self)
        #expect(header.contains("\"refs\":[\"bb\",\"cc\"]"))
        #expect(header.contains("\"acked\":[\"dd\"]"))
        #expect(try LaneBatch.decode(withRefs) == referenced)
        // Only one kind: the other key stays out.
        let ackedOnly = try LaneBatch(ackedRefs: ["dd"]).encoded()
        #expect(!String(decoding: ackedOnly, as: UTF8.self).contains("\"refs\""))
        // Bytes before the change decode as before: no references.
        #expect(try LaneBatch.decode(encoded).chunkRefs.isEmpty)
        #expect(try LaneBatch.decode(encoded).ackedRefs.isEmpty)
    }

    @Test func aMirrorsQueuedChunkGivesWayToAnotherRoleButNotWhatItHasInFlight() {
        // Standby before mirrors: a mirror's queue holds back only another mirror; once its frame
        // is produced (or the device acked it), anyone takes the reference.
        let ledger = LaneFollowerChunks()
        let mirror = LaneSubject.session(sessionID: SessionID(rawValue: "mirror"))
        let other = LaneSubject.session(sessionID: SessionID(rawValue: "other-mirror"))
        let standby = LaneSubject.session(sessionID: SessionID(rawValue: "standby"))
        let root = LaneSubject.projectRoot(projectUUID: UUID(), writerDeviceID: "owner")
        let at = Stream.at
        #expect(ledger.claim("c1", peer: "p", lane: mirror, role: .mirror, now: at))
        #expect(ledger.reference("c1", peer: "p", lane: other, role: .mirror, now: at) == .carried)
        #expect(ledger.reference("c1", peer: "p", lane: standby, role: .standby, now: at) == nil)
        #expect(ledger.reference("c1", peer: "p", lane: root, role: .follower, now: at) == nil)
        // The standby's ask takes the claim; the mirror references it from then on.
        #expect(ledger.claim("c1", peer: "p", lane: standby, role: .standby, now: at))
        #expect(ledger.holder("c1", peer: "p")?.lane == standby)
        #expect(ledger.reference("c1", peer: "p", lane: mirror, role: .mirror, now: at) == .carried)
        // A chunk a mirror has in flight is referenced whoever asks.
        #expect(ledger.claim("c2", peer: "p", lane: mirror, role: .mirror, now: at))
        ledger.sent(["c2"], peer: "p", lane: mirror, role: .mirror, frameSeq: 1)
        #expect(ledger.reference("c2", peer: "p", lane: standby, role: .standby, now: at) == .carried)
        #expect(!ledger.claim("c2", peer: "p", lane: standby, role: .standby, now: at))
        // A standby's claim holds a mirror back as any lane's does.
        #expect(ledger.claim("c3", peer: "p", lane: standby, role: .standby, now: at))
        #expect(!ledger.claim("c3", peer: "p", lane: mirror, role: .mirror, now: at))
    }
}
