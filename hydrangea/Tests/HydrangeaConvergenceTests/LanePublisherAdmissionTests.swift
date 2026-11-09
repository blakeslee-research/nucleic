import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// S2 Brief D: the publisher admits every frame per follower before producing it, parks a
/// follower it may not send to, and catches it up later from the ring in opSeq order (captures
/// coalesce), with explicit resets, owed fences at their cut, and paced missing-chunk resends.
@Suite("Lane publisher admission", .serialized)
struct LanePublisherAdmissionTests {
    typealias Stream = LaneOpStreamTests

    /// The node's side of the seam: a peer is closed, open, or allowed a number of frames.
    final class Gate {
        var closed: Set<String> = []
        var allowance: [String: Int] = [:]
        private(set) var asks: [(peer: String, bytes: Int, admitted: Bool)] = []

        func admit(_ peer: String, _ bytes: Int) -> Bool {
            var ok = !closed.contains(peer)
            if ok, let left = allowance[peer] {
                ok = left > 0
                if ok { allowance[peer] = left - 1 }
            }
            asks.append((peer, bytes, ok))
            return ok
        }

        func open(_ peer: String) {
            closed.remove(peer)
            allowance[peer] = nil
        }
    }

    struct Rig {
        let repo: GitTestRepo
        var publisher: LanePublisher
        var replicas: [String: LaneReplica]
        let base: URL

        func file(_ peer: String, _ path: String) -> Data? {
            FileManager.default.contents(
                atPath: base.appendingPathComponent(peer).appendingPathComponent("tree")
                    .appendingPathComponent(path).path)
        }
    }

    static func rig(
        peers: [String] = ["standby"], ringOps: Int = LaneOpLog.defaultMaxOps,
        setUp: (GitTestRepo) throws -> Void = { _ in }
    ) async throws -> Rig {
        let repo = try await GitTestRepo()
        try setUp(repo)
        let base = URL(fileURLWithPath: repo.container).appendingPathComponent("followers")
        var publisher = LanePublisher(
            subject: Stream.subject, writerDeviceID: "owner", ownerGeneration: 1,
            sealer: Stream.sealer, capturer: LaneCapturer(root: repo.root, key: Stream.key),
            log: LaneOpLog(epoch: 100, maxOps: ringOps))
        publisher.seed(await LaneCapturer.list(root: repo.root))
        var replicas: [String: LaneReplica] = [:]
        for peer in peers {
            let root = base.appendingPathComponent(peer)
            replicas[peer] = LaneReplica(
                subject: Stream.subject, treeRoot: root.appendingPathComponent("tree"),
                stateRoot: root.appendingPathComponent("state"),
                cache: LaneChunkCache(directory: root.appendingPathComponent("chunks")))
        }
        return Rig(repo: repo, publisher: publisher, replicas: replicas, base: base)
    }

    /// Delivers `frames` to `peer`'s replica in order, feeding its acks and re-attaches back
    /// through the gate, until nothing is left in flight.
    @discardableResult
    static func pump(
        _ frames: [LaneFrame], _ rig: inout Rig, peer: String = "standby", gate: Gate
    ) -> [LaneReceipt] {
        var queue = frames
        var receipts: [LaneReceipt] = []
        var guardrail = 0
        let replica = rig.replicas[peer]!
        while !queue.isEmpty, guardrail < 5_000 {
            guardrail += 1
            let receipt = replica.receive(queue.removeFirst(), sealer: Stream.sealer)
            receipts.append(receipt)
            if let ack = receipt.ack {
                queue += rig.publisher.receive(ack, from: peer, now: Stream.at, admit: gate.admit)
            }
            if receipt.reattach {
                if receipt.resetRequired { replica.dropCursor() }
                queue += rig.publisher.attach(
                    peer: peer, request: Stream.request(cursor: replica.cursor), now: Stream.at,
                    admit: gate.admit)
            }
        }
        return receipts
    }

    static func publish(_ rig: inout Rig, gate: Gate) async -> [String: [LaneFrame]] {
        rig.publisher.publish(
            await LaneCapturer.list(root: rig.repo.root), now: Stream.at, admit: gate.admit)
    }

    static func opened(_ frame: LaneFrame) -> LaneBatch? {
        frame.sealedOps.flatMap { try? Stream.sealer.open($0, keyGeneration: frame.keyGeneration) }
    }

    static func expectSameTree(
        _ rig: Rig, peer: String = "standby", sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(rig.replicas[peer]?.treeID == rig.publisher.treeID, sourceLocation: sourceLocation)
        for (path, entry) in rig.publisher.capturer.entries where entry.kind == .file {
            let owner = FileManager.default.contents(atPath: rig.repo.root + "/" + path)
            #expect(rig.file(peer, path) == owner, "\(path)", sourceLocation: sourceLocation)
        }
    }

    /// The ops in `frames` run densely on from `produced`; returns the last.
    static func expectDense(
        _ frames: [LaneFrame], after produced: UInt64,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> UInt64 {
        var last = produced
        for range in frames.compactMap(\.opSeqRange) {
            #expect(range.lowerBound == last + 1, sourceLocation: sourceLocation)
            last = range.upperBound
        }
        return last
    }

    // MARK: - Parking and coalescing

    @Test func aParkedFollowerCatchesUpInOrderOnceAdmittedAgain() async throws {
        var rig = try await Self.rig { repo in try repo.write("a.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)
        Self.expectSameTree(rig)
        let produced = try #require(rig.publisher.followers["standby"]?.producedOpSeq)

        gate.closed = ["standby"]
        for round in 0..<3 {
            try rig.repo.write("a.txt", "\(round + 1)\n")
            try rig.repo.write("n\(round).txt", "new \(round)\n")
            let frames = await Self.publish(&rig, gate: gate)
            #expect(frames["standby"]?.isEmpty == true)
        }
        let tip = rig.publisher.cursor.opSeq
        #expect(tip > produced)
        #expect(rig.publisher.isParked("standby"))
        #expect(rig.publisher.parkedPeers == ["standby"])
        #expect(rig.publisher.followers["standby"]?.producedOpSeq == produced)
        #expect(rig.publisher.stats.admissionsRefused >= 3)
        #expect(!rig.publisher.allFollowersApplied(through: tip))

        gate.open("standby")
        let frames = rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit)
        // Three captures' ops, from the ring, in one dense run.
        #expect(Self.expectDense(frames, after: produced) == tip)
        #expect(!rig.publisher.isParked("standby"))
        Self.pump(frames, &rig, gate: gate)
        Self.expectSameTree(rig)
        #expect(rig.publisher.allFollowersApplied(through: tip))
        #expect(rig.publisher.stats.resets == 1)
        #expect(rig.publisher.stats.budgetResets == 0)
    }

    @Test func aFollowerLaggingBeyondTheRingResetsExactlyOnceAndConverges() async throws {
        var rig = try await Self.rig(ringOps: 4) { repo in try repo.write("f.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)

        gate.closed = ["standby"]
        for round in 0..<6 {
            try rig.repo.write("f.txt", "round \(round)\n")
            _ = await Self.publish(&rig, gate: gate)
        }
        // A fence cut while it is parked, at the tip: owed, and after the reset at or below it.
        let owed = rig.publisher.fence(
            stepIndex: 1, transcriptSeq: 7, checkpoint: nil, nativeCut: nil, now: Stream.at,
            admit: gate.admit)
        #expect(owed["standby"] == nil)
        #expect(rig.publisher.followers["standby"]?.owedFenceCount == 1)
        let tip = rig.publisher.cursor.opSeq

        gate.open("standby")
        let frames = rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit)
        #expect(rig.publisher.stats.budgetResets == 1)
        #expect(rig.publisher.stats.resets == 2)
        #expect(frames.first?.reset?.opSeq == tip)
        let last = try #require(frames.firstIndex { Self.opened($0)?.snapshot?.last == true })
        #expect(frames.count == last + 2)
        #expect(frames[last + 1].checkpointLaneOpSeq == tip)
        #expect(frames[last + 1].checkpointTranscriptSeq == 7)
        Self.pump(frames, &rig, gate: gate)
        Self.expectSameTree(rig)
        #expect(rig.replicas["standby"]?.state.checkpoint?.transcriptSeq == 7)

        // Caught up again: the next capture goes as ops, with no further reset.
        try rig.repo.write("f.txt", "after\n")
        let next = await Self.publish(&rig, gate: gate)["standby"] ?? []
        #expect(!next.isEmpty && next.allSatisfy { $0.reset == nil })
        Self.pump(next, &rig, gate: gate)
        Self.expectSameTree(rig)
        #expect(rig.publisher.stats.budgetResets == 1)
        #expect(rig.publisher.stats.resets == 2)
    }

    // MARK: - Fences

    @Test func owedFencesGoOutInOrderExactlyAtTheirCut() async throws {
        var rig = try await Self.rig { repo in try repo.write("a.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)
        let produced = try #require(rig.publisher.followers["standby"]?.producedOpSeq)

        gate.closed = ["standby"]
        var cuts: [(opSeq: UInt64, transcriptSeq: UInt64, treeID: String)] = []
        for (index, path) in ["a.txt", "b.txt"].enumerated() {
            try rig.repo.write(path, "step \(index)\n")
            _ = await Self.publish(&rig, gate: gate)
            let transcriptSeq = UInt64(10 * (index + 1))
            cuts.append((rig.publisher.cursor.opSeq, transcriptSeq, rig.publisher.treeID))
            #expect(rig.publisher.fence(
                stepIndex: index, transcriptSeq: transcriptSeq, checkpoint: nil, nativeCut: nil,
                now: Stream.at, admit: gate.admit).isEmpty)
        }
        try rig.repo.write("c.txt", "after the last fence\n")
        _ = await Self.publish(&rig, gate: gate)
        #expect(rig.publisher.followers["standby"]?.owedFenceCount == 2)

        gate.open("standby")
        let frames = rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit)
        var last = produced
        var fences: [(opSeq: UInt64, transcriptSeq: UInt64?, treeID: String?)] = []
        for frame in frames {
            if let range = frame.opSeqRange {
                #expect(range.lowerBound == last + 1)
                last = range.upperBound
            }
            if let cut = frame.checkpointLaneOpSeq {
                // Exactly at its cut: every op through it out, none past it.
                #expect(cut == last)
                fences.append((cut, frame.checkpointTranscriptSeq, Self.opened(frame)?.treeID))
            }
        }
        #expect(last == rig.publisher.cursor.opSeq)
        #expect(fences.map(\.opSeq) == cuts.map(\.opSeq))
        #expect(fences.map(\.transcriptSeq) == cuts.map(\.transcriptSeq))
        // Each carries the tree as it stood at its cut, so the follower's drift check holds.
        #expect(fences.map(\.treeID) == cuts.map(\.treeID))
        let receipts = Self.pump(frames, &rig, gate: gate)
        #expect(!receipts.contains { $0.resetRequired })
        Self.expectSameTree(rig)
        #expect(rig.replicas["standby"]?.state.checkpoint?.transcriptSeq == 20)
        #expect(rig.publisher.stats.resets == 1)
    }

    // MARK: - Missing chunks

    @Test func aHundredThousandMissingChunksGoInAdmittedBatchesAndADuplicateAckResendsNothing()
        throws
    {
        let count = 100_000
        let ids = (0..<count).map { "missing-\($0)" }
        var chunks: [String: Data] = [:]
        for (index, id) in ids.enumerated() {
            chunks[id] = Data(repeating: UInt8(index % 251), count: 256)
        }
        var log = LaneOpLog(epoch: 5)
        log.append(
            [.write(path: "big.bin", executable: false, size: UInt64(count * 256), digest: "d",
                chunks: ids)],
            newChunks: chunks)
        let root = NSTemporaryDirectory() + "lane-admission-\(UUID().uuidString)"
        var publisher = LanePublisher(
            subject: Stream.subject, writerDeviceID: "owner", ownerGeneration: 1,
            sealer: Stream.sealer, capturer: LaneCapturer(root: root, key: Stream.key), log: log)
        let gate = Gate()
        let reset = publisher.attach(
            peer: "f", request: Stream.request(cursor: nil), now: Stream.at, admit: gate.admit)
        let resetFrame = try #require(reset.last?.frameSeq)
        let ack = LaneAck(
            subject: Stream.subject, epoch: 5, frameSeq: resetFrame, appliedOpSeq: 0,
            missingChunks: ids)

        gate.allowance["f"] = 3
        let asked = gate.asks.count
        let first = publisher.receive(ack, from: "f", now: Stream.at, admit: gate.admit)
        // One batch read and asked for at a time: three admitted, the fourth refused.
        #expect(first.count == 3)
        #expect(gate.asks.count - asked == 4)
        #expect(publisher.isParked("f"))
        var sent: [String] = []
        for (frame, ask) in zip(first, gate.asks[asked...]) {
            let sealed = try #require(frame.sealedOps)
            #expect(sealed.count <= LaneFrame.maxSealedOpsBytes)
            #expect(ask.admitted && ask.bytes >= sealed.count)
            sent += try #require(Self.opened(frame)).chunks.keys
        }
        #expect(publisher.followers["f"]?.queuedMissingChunks == count - sent.count)

        // The same ack again: what is queued or in a frame it predates is not queued twice.
        gate.open("f")
        let rest = publisher.receive(ack, from: "f", now: Stream.at, admit: gate.admit)
        #expect(rest.count > 1)
        for frame in rest { sent += try #require(Self.opened(frame)).chunks.keys }
        #expect(sent.count == count)
        #expect(Set(sent).count == count)
        #expect(publisher.stats.chunksSent == count)
        #expect(!publisher.isParked("f"))
        #expect(publisher.stats.resets == 1)

        // Named again by an ack that has seen its frame: lost after all, so resent once.
        let after = LaneAck(
            subject: Stream.subject, epoch: 5, frameSeq: try #require(rest.last?.frameSeq),
            appliedOpSeq: 0, missingChunks: [ids[0]])
        let again = publisher.receive(after, from: "f", now: Stream.at, admit: gate.admit)
        #expect(again.count == 1)
        #expect(again.first.flatMap(Self.opened)?.chunks.keys.sorted() == [ids[0]])
    }

    // MARK: - Independence

    @Test func aFastAndASlowFollowerAreIndependent() async throws {
        var rig = try await Self.rig(peers: ["fast", "slow"]) { repo in
            try repo.write("a.txt", "0\n")
        }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        for peer in ["fast", "slow"] {
            Self.pump(
                rig.publisher.attach(
                    peer: peer, request: Stream.request(cursor: nil), now: Stream.at,
                    admit: gate.admit),
                &rig, peer: peer, gate: gate)
        }
        gate.closed = ["slow"]
        for round in 0..<3 {
            try rig.repo.write("a.txt", "\(round + 1)\n")
            try Stream.noise(200_000, seed: UInt64(round)).write(
                to: URL(fileURLWithPath: rig.repo.root + "/blob\(round).bin"))
            let frames = await Self.publish(&rig, gate: gate)
            #expect(frames["slow"]?.isEmpty == true)
            let fast = frames["fast"] ?? []
            #expect(!fast.isEmpty)
            Self.pump(fast, &rig, peer: "fast", gate: gate)
            Self.expectSameTree(rig, peer: "fast")
        }
        #expect(!rig.publisher.isParked("fast"))
        #expect(rig.publisher.isParked("slow"))
        #expect(rig.publisher.parkedPeers == ["slow"])

        gate.open("slow")
        Self.pump(
            rig.publisher.catchUp(peer: "slow", now: Stream.at, admit: gate.admit), &rig,
            peer: "slow", gate: gate)
        Self.expectSameTree(rig, peer: "slow")
        #expect(rig.publisher.stats.resets == 2)
        #expect(rig.publisher.stats.budgetResets == 0)
        #expect(rig.publisher.allFollowersApplied(through: rig.publisher.cursor.opSeq))
    }

    // MARK: - Resets

    @Test func aLargeListingResetGoesOutOnePartAtATime() async throws {
        // Long paths so the listing overflows one frame without tens of thousands of files.
        let dir = ["d", "e", "f", "g"].map { String(repeating: $0, count: 200) }
            .joined(separator: "/")
        var rig = try await Self.rig { repo in
            for index in 0..<4_500 { try repo.write("\(dir)/file-\(index).txt", "\(index)\n") }
        }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        gate.allowance["standby"] = 1
        let attached = rig.publisher.attach(
            peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
            admit: gate.admit)
        #expect(attached.count == 1)
        let part0 = try #require(attached.first.flatMap(Self.opened)?.snapshot)
        #expect(attached.first?.reset != nil)
        #expect(part0.part == 0 && !part0.last)
        #expect(rig.publisher.followers["standby"]?.isResetting == true)
        #expect(rig.publisher.isParked("standby"))
        // Mid-reset the lane counts as not applied.
        #expect(!rig.publisher.allFollowersApplied(through: rig.publisher.cursor.opSeq))

        // A capture during the reset: the last part goes first, and no op before it.
        try rig.repo.write("late.txt", "late\n")
        gate.allowance["standby"] = 1
        let during = await Self.publish(&rig, gate: gate)["standby"] ?? []
        #expect(during.count == 1)
        let part1 = try #require(during.first.flatMap(Self.opened))
        #expect(part1.snapshot?.part == 1 && part1.snapshot?.last == true)
        #expect(part1.ops.isEmpty)
        #expect(rig.publisher.followers["standby"]?.isResetting == false)
        #expect(rig.publisher.isParked("standby"))
        #expect(!rig.publisher.allFollowersApplied(through: rig.publisher.cursor.opSeq))

        gate.open("standby")
        let receipts = Self.pump(attached + during, &rig, gate: gate)
        #expect(receipts.contains { $0.completedReset })
        Self.expectSameTree(rig)
        #expect(rig.file("standby", "late.txt") == Data("late\n".utf8))
        #expect(rig.publisher.allFollowersApplied(through: rig.publisher.cursor.opSeq))
        #expect(rig.publisher.stats.resets == 1)
    }

    @Test func aCursorResumeReturnsAHeaderAndReplaysThroughCatchUp() async throws {
        var rig = try await Self.rig { repo in try repo.write("a.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)
        rig.publisher.detach(peer: "standby")
        try rig.repo.write("a.txt", "1\n")
        _ = await Self.publish(&rig, gate: gate)
        let cursor = try #require(rig.replicas["standby"]?.cursor)

        gate.closed = ["standby"]
        let resumed = rig.publisher.attach(
            peer: "standby", request: Stream.request(cursor: cursor), now: Stream.at,
            admit: gate.admit)
        #expect(resumed.count == 1)
        #expect(resumed.first?.sealedOps == nil && resumed.first?.reset == nil)
        #expect(rig.publisher.followers["standby"]?.producedOpSeq == cursor.opSeq)
        #expect(rig.publisher.isParked("standby"))
        // Keepalives only where the node says the outbox is empty.
        let later = Stream.at.addingTimeInterval(LanePublisher.keepaliveInterval)
        #expect(rig.publisher.keepalives(now: later, eligible: { _ in false }).isEmpty)
        #expect(rig.publisher.keepalives(now: later)["standby"]?.count == 1)

        gate.open("standby")
        let replay = rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit)
        #expect(Self.expectDense(replay, after: cursor.opSeq) == rig.publisher.cursor.opSeq)
        Self.pump(resumed + replay, &rig, gate: gate)
        Self.expectSameTree(rig)
        #expect(rig.publisher.stats.cursorResumes == 1)
        #expect(rig.publisher.stats.resets == 1)
    }

    /// A follower that merely stalled (its keepalives sat behind another lane's reset on the one
    /// connection) re-attaches with the cursor it holds, while the owner still has its follower
    /// record: the ring replays it, no reset begins, and the owner counts a resume.
    @Test func aStallReattachWithAValidCursorResumesWithoutAReset() async throws {
        var rig = try await Self.rig { repo in try repo.write("a.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)
        Self.expectSameTree(rig)
        #expect(rig.publisher.stats.resets == 1)
        #expect(rig.publisher.followers["standby"]?.resetsBegun == 1)

        // The follower hears nothing for its allowance while the owner moves on a little.
        try rig.repo.write("a.txt", "1\n")
        _ = await Self.publish(&rig, gate: gate)
        let cursor = try #require(rig.replicas["standby"]?.cursor)
        let request = Stream.request(cursor: cursor)
        #expect(rig.publisher.attachResetReason(for: request) == nil)

        // The re-attach, the follower record still there (no detach in between).
        let resumed = rig.publisher.attach(
            peer: "standby", request: request, now: Stream.at, admit: gate.admit)
        #expect(resumed.allSatisfy { $0.reset == nil })
        #expect(rig.publisher.stats.cursorResumes == 1)
        #expect(rig.publisher.stats.resets == 1)
        #expect(rig.publisher.followers["standby"]?.resetsBegun == 1)
        #expect(rig.publisher.followers["standby"]?.isResetting == false)
        Self.pump(resumed, &rig, gate: gate)
        Self.expectSameTree(rig)

        // And again, with nothing new: a header alone, still no reset.
        let again = rig.publisher.attach(
            peer: "standby", request: Stream.request(cursor: rig.replicas["standby"]?.cursor),
            now: Stream.at, admit: gate.admit)
        #expect(again.count == 1 && again.first?.isHeaderOnly == true)
        #expect(rig.publisher.stats.cursorResumes == 2)
        #expect(rig.publisher.stats.resets == 1)
    }

    /// A follower whose cursor fell out of the ring still resets, and the reason says so.
    @Test func aStallReattachBehindTheRingStillResets() async throws {
        var rig = try await Self.rig(ringOps: 4) { repo in try repo.write("f.txt", "0\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        Self.pump(
            rig.publisher.attach(
                peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
                admit: gate.admit),
            &rig, gate: gate)
        let cursor = try #require(rig.replicas["standby"]?.cursor)

        // Silent while the owner's ring (4 ops) turned over: the follower holds the old cursor.
        for round in 0..<8 {
            try rig.repo.write("f.txt", "round \(round)\n")
            try rig.repo.write("g\(round).txt", "n\n")
            _ = await Self.publish(&rig, gate: gate)
        }
        let request = Stream.request(cursor: cursor)
        #expect(rig.publisher.attachResetReason(for: request) == .staleCursor)

        let frames = rig.publisher.attach(
            peer: "standby", request: request, now: Stream.at, admit: gate.admit)
        #expect(frames.first?.reset != nil)
        #expect(rig.publisher.stats.resets == 2)
        #expect(rig.publisher.stats.cursorResumes == 0)
        Self.pump(frames, &rig, gate: gate)
        Self.expectSameTree(rig)
    }

    // MARK: - Canary 1036: no new bulk reset into a backlogged connection

    /// A cold attach whose connection is backlogged (`resetStartHeld`) begins its reset but sends
    /// nothing of it: no admission is asked, nothing is listed or recorded, and no keepalive goes
    /// out ahead of it. Once the backlog drains, a catch-up starts it and the follower converges.
    @Test func aNewResetIsHeldWhileItsFollowersConnectionIsBacklogged() async throws {
        var rig = try await Self.rig { repo in try repo.write("f.txt", "held\n") }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        rig.publisher.resetStartHeld = ["standby"]
        let held = rig.publisher.attach(
            peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
            admit: gate.admit)
        #expect(held.isEmpty)
        #expect(rig.publisher.stats.resetStartsHeld == 1)
        #expect(gate.asks.isEmpty)
        #expect(rig.publisher.resetEvents.isEmpty)
        #expect(rig.publisher.isParked("standby"))
        #expect(rig.publisher.followers["standby"]?.isResetting == true)
        #expect(rig.publisher.keepalives(now: Stream.at.addingTimeInterval(60))["standby"] == nil)

        // Still backlogged: a catch-up holds it again.
        #expect(rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit).isEmpty)
        #expect(rig.publisher.stats.resetStartsHeld == 2)

        // Drained: the reset starts, and the follower takes the tree.
        rig.publisher.resetStartHeld = []
        let frames = rig.publisher.catchUp(peer: "standby", now: Stream.at, admit: gate.admit)
        #expect(frames.first?.reset != nil)
        #expect(rig.publisher.resetEvents.count == 1)
        Self.pump(frames, &rig, gate: gate)
        Self.expectSameTree(rig)
    }

    /// The hold is per peer: another follower of the same lane on a clear connection resets at
    /// once, and a reset already under way for the held peer is not stopped by it.
    @Test func aBacklogHoldsOnlyItsOwnPeersNewReset() async throws {
        var rig = try await Self.rig(peers: ["standby", "mirror"]) { repo in
            try repo.write("f.txt", "one\n")
        }
        defer { rig.repo.cleanup() }
        let gate = Gate()
        rig.publisher.resetStartHeld = ["standby"]
        let clear = rig.publisher.attach(
            peer: "mirror", request: Stream.request(cursor: nil), now: Stream.at,
            admit: gate.admit)
        #expect(clear.first?.reset != nil)
        let held = rig.publisher.attach(
            peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
            admit: gate.admit)
        #expect(held.isEmpty)
        #expect(rig.publisher.stats.resetStartsHeld == 1)
        Self.pump(clear, &rig, peer: "mirror", gate: gate)
        Self.expectSameTree(rig, peer: "mirror")

        // The mirror's connection backlogs after its reset went out: what it is owed still goes.
        rig.publisher.resetStartHeld = ["standby", "mirror"]
        try rig.repo.write("g.txt", "two\n")
        let published = await Self.publish(&rig, gate: gate)
        #expect(published["mirror"]?.isEmpty == false)
        #expect(published["standby"]?.isEmpty ?? true)
        Self.pump(published["mirror"] ?? [], &rig, peer: "mirror", gate: gate)
        Self.expectSameTree(rig, peer: "mirror")
    }
}
