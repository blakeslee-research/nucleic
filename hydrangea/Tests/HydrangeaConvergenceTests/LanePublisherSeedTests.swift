import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B5 (D14): an owner that restarts with an edit parked seeds the lane's version of the path, not
/// the edit on disk, so the first reset never streams the unauthorized edit to a follower.
@Suite("Lane publisher seed retention", .serialized)
struct LanePublisherSeedTests {
    typealias Stream = LaneOpStreamTests

    /// A synced pair, then an owner "restart" (epoch 200) with `a.txt` edited on disk and parked
    /// and `new.txt` created by the edit. Returns the lane's entry for `a.txt` as parked.
    static func restarted(
        retaining: Bool = true, extra: (GitTestRepo) throws -> Void = { _ in }
    ) async throws -> (pair: Stream.Pair, laneEntry: LaneEntry) {
        var pair = try await Stream.pair { repo in
            try repo.write("a.txt", "lane\n")
            try repo.write("keep.txt", "keep\n")
        }
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &pair)
        let laneEntry = try #require(pair.publisher.capturer.entries["a.txt"])
        // The edit, then the process dies and comes back.
        try pair.repo.write("a.txt", "edited while parked\n")
        try pair.repo.write("new.txt", "created by the edit\n")
        try extra(pair.repo)
        var restarted = LanePublisher(
            subject: Stream.subject, writerDeviceID: "owner", ownerGeneration: 1,
            sealer: Stream.sealer, capturer: LaneCapturer(root: pair.repo.root, key: Stream.key),
            log: LaneOpLog(epoch: 200))
        let listing = await LaneCapturer.list(root: pair.repo.root)
        var parked: [String: LaneEntry?] = [:]
        if retaining {
            parked.updateValue(laneEntry, forKey: "a.txt")
            parked.updateValue(nil, forKey: "new.txt")
        }
        restarted.seed(listing, retaining: parked)
        pair.publisher = restarted
        return (pair, laneEntry)
    }

    @Test func aRetainedPathIsSeededAsTheLanesVersionAndUncertain() async throws {
        var (pair, laneEntry) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        let seeded = try #require(pair.publisher.capturer.entries["a.txt"])
        #expect(seeded.digest == laneEntry.digest)
        #expect(pair.publisher.capturer.uncertain.contains("a.txt"))
        // A file only the edit created is out of the shadow altogether.
        #expect(pair.publisher.capturer.entries["new.txt"] == nil)
        // Nothing but the retained path is uncertain.
        #expect(pair.publisher.capturer.uncertain == ["a.txt"])
        // No bytes were taken into the ring for it.
        #expect(pair.publisher.log.heldBytes == 0)
        #expect(pair.publisher.log.lastOpSeq == 0)
    }

    @Test func theFirstResetNeverCarriesTheParkedEdit() async throws {
        var (pair, laneEntry) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        let frames = pair.publisher.attach(
            peer: "standby", request: Stream.request(cursor: pair.replica.cursor), now: Stream.at)
        var carried: [String: LaneEntry] = [:]
        var chunkIDs: Set<String> = []
        for frame in frames {
            guard let batch = frame.sealedOps.flatMap({
                try? Stream.sealer.open($0, keyGeneration: frame.keyGeneration)
            }) else { continue }
            carried.merge(batch.snapshot?.entries ?? [:]) { $1 }
            chunkIDs.formUnion(batch.chunks.keys)
        }
        #expect(carried["a.txt"]?.digest == laneEntry.digest)
        #expect(carried["new.txt"] == nil)
        // The reset lists it digest-only: the follower keeps its own bytes, none travel.
        #expect(carried["a.txt"]?.chunks == nil)
        #expect(carried["keep.txt"]?.chunks != nil)
        #expect(chunkIDs.isEmpty)
        Stream.pump(frames, &pair)
        #expect(pair.file("a.txt") == Data("lane\n".utf8))
        #expect(pair.file("new.txt") == nil)
        #expect(pair.replica.cursor == LaneCursor(epoch: 200, opSeq: 0))
        #expect(pair.replica.treeID == pair.publisher.treeID)
    }

    @Test func aResetThatRestartsFromTheTipStillKeepsTheLanesVersion() async throws {
        var (pair, laneEntry) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        // The attach produced nothing yet (a closed admission), so ops captured before the first
        // part go out make the pending reset start over from the tip.
        let frames = pair.publisher.attach(
            peer: "standby", request: Stream.request(cursor: nil), now: Stream.at,
            admit: { _, _ in false })
        #expect(frames.isEmpty)
        try pair.repo.write("keep.txt", "keep, changed\n")
        let listing = await LaneCapturer.list(root: pair.repo.root)
        // Phase 4 withholds the parked set.
        let published = pair.publisher.publish(
            listing, withholding: ["a.txt", "new.txt"], now: Stream.at, admit: { _, _ in true })
        Stream.pump(published["standby"] ?? [], &pair)
        #expect(pair.publisher.capturer.entries["a.txt"]?.digest == laneEntry.digest)
        #expect(pair.replica.treeID == pair.publisher.treeID)
        #expect(pair.file("keep.txt") == Data("keep, changed\n".utf8))
        #expect(pair.file("a.txt") == Data("lane\n".utf8))
        #expect(pair.file("new.txt") == nil)
        // Authorized later, the edit streams as an ordinary write.
        let released = pair.publisher.publish(
            await LaneCapturer.list(root: pair.repo.root), now: Stream.at,
            admit: { _, _ in true })
        Stream.pump(released["standby"] ?? [], &pair)
        #expect(pair.file("a.txt") == Data("edited while parked\n".utf8))
        #expect(pair.file("new.txt") == Data("created by the edit\n".utf8))
        #expect(pair.replica.treeID == pair.publisher.treeID)
    }

    @Test func aWithheldCaptureKeepsTheEditOutAndTheAuthorizedOneStreamsIt() async throws {
        var (pair, laneEntry) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        Stream.pump(
            pair.publisher.attach(
                peer: "standby", request: Stream.request(cursor: pair.replica.cursor), now: Stream.at),
            &pair)
        let listing = await LaneCapturer.list(root: pair.repo.root)
        // Phase 4 withholds the parked set: nothing is captured for it, edit still on disk.
        let withheld = pair.publisher.capturer.changedPaths(listing).subtracting(["a.txt", "new.txt"])
        #expect(withheld.isEmpty)
        var capturer = pair.publisher.capturer
        let held = capturer.capture(listing, withholding: ["a.txt", "new.txt"])
        #expect(held.ops.isEmpty)
        #expect(capturer.entries["a.txt"]?.digest == laneEntry.digest)
        #expect(capturer.entries["new.txt"] == nil)
        #expect(capturer.uncertain.contains("a.txt"))
        // Authorized: the edit is read, differs from the lane's version, and streams.
        let released = capturer.capture(listing)
        let paths = released.ops.compactMap { op -> String? in
            if case .write(let path, _, _, _, _) = op { return path } else { return nil }
        }
        #expect(Set(paths) == ["a.txt", "new.txt"])
        #expect(capturer.entries["a.txt"]?.digest != laneEntry.digest)
        #expect(!capturer.uncertain.contains("a.txt"))
    }

    @Test func aRevertedEditLeavesNothingToStream() async throws {
        var (pair, _) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        // The edit is put back: disk equals the lane's version again.
        try pair.repo.write("a.txt", "lane\n")
        try FileManager.default.removeItem(atPath: pair.repo.root + "/new.txt")
        let listing = await LaneCapturer.list(root: pair.repo.root)
        let published = pair.publisher.publish(listing, now: Stream.at, admit: { _, _ in true })
        #expect(published.values.allSatisfy { $0.isEmpty })
        #expect(pair.publisher.log.lastOpSeq == 0)
        #expect(pair.publisher.capturer.uncertain.isEmpty)
    }

    @Test func aMissingChunkOfARetainedPathIsNotAnswerableAndDoesNotLoopResets() async throws {
        var (pair, _) = try await Self.restarted()
        defer { pair.repo.cleanup() }
        _ = pair.publisher.attach(
            peer: "standby", request: Stream.request(cursor: nil), now: Stream.at)
        let resets = pair.publisher.stats.resets
        // A follower asking for a chunk only the retained path names (the lane's old bytes).
        let ids = pair.publisher.capturer.entries["a.txt"]?.chunks ?? []
        #expect(!ids.isEmpty)
        let ack = LaneAck(
            subject: Stream.subject, epoch: 200, frameSeq: 1, appliedOpSeq: 0, missingChunks: ids)
        _ = pair.publisher.receive(ack, from: "standby", now: Stream.at)
        #expect(pair.publisher.stats.resets == resets)
    }

    @Test func aDegradedListingRefusesTheSeedWhateverIsRetained() async throws {
        var pair = try await Stream.pair { repo in try repo.write("a.txt", "lane\n") }
        defer { pair.repo.cleanup() }
        let before = pair.publisher.treeID
        var listing = await LaneCapturer.list(root: pair.repo.root)
        listing.completeness = .degraded("git timed out")
        var parked: [String: LaneEntry?] = [:]
        parked.updateValue(nil, forKey: "a.txt")
        let outcome = pair.publisher.seed(listing, retaining: parked)
        guard case .refused = outcome else {
            Issue.record("a degraded listing must be refused")
            return
        }
        #expect(pair.publisher.treeID == before)
        #expect(pair.publisher.capturer.entries["a.txt"] != nil)
    }
}
