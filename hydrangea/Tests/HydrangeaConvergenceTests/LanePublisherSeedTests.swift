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
