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

    // MARK: - Independence

    // MARK: - Resets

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

    // MARK: - Canary 1036: no new bulk reset into a backlogged connection

}
