import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// C5 P8's adopt-as-baseline replica option (`LaneReplicaOptions.parkRoot`): a replica writing into
/// a tree its owner edits takes a reset, and every op after it, three ways against the baseline the
/// caller gave it. What the lane changed is written, what only the tree changed stays, and a path
/// both changed is parked: the tree's version stays, the lane's is set aside and becomes the
/// baseline. The lane here is a guest's checkout (the publisher's tree); the replica writes into
/// the owner's worktree.
@Suite("Lane adopt-as-baseline", .serialized)
struct LaneAdoptAsBaselineTests {
    typealias Stream = LaneOpStreamTests
    static let subject = LaneSubject.lease(leaseID: UUID(uuidString: "00000000-0000-0000-0000-0000000000c5")!)

    struct Setup {
        let repo: GitTestRepo
        var publisher: LanePublisher
        let replica: LaneReplica
        let ownerTree: URL
        let parkRoot: URL

        func owner(_ path: String) -> String? {
            FileManager.default.contents(atPath: ownerTree.appendingPathComponent(path).path)
                .map { String(decoding: $0, as: UTF8.self) }
        }

        func writeOwner(_ path: String, _ text: String) throws {
            let url = ownerTree.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func aside(_ parked: LaneParked) -> String? {
            guard let aside = parked.aside else { return nil }
            return FileManager.default.contents(atPath: parkRoot.appendingPathComponent(aside).path)
                .map { String(decoding: $0, as: UTF8.self) }
        }

        /// Delivers frames, acks and re-attaches until nothing is in flight.
        @discardableResult
        mutating func pump(_ frames: [LaneFrame]) -> [LaneReceipt] {
            var queue = frames
            var receipts: [LaneReceipt] = []
            var guardrail = 0
            while !queue.isEmpty, guardrail < 1_000 {
                guardrail += 1
                let receipt = replica.receive(queue.removeFirst(), sealer: Stream.sealer)
                receipts.append(receipt)
                if let ack = receipt.ack { queue += publisher.receive(ack, from: "owner", now: Stream.at) }
                if receipt.reattach {
                    if receipt.resetRequired { replica.dropCursor() }
                    queue += publisher.attach(peer: "owner", request: request(), now: Stream.at)
                }
            }
            return receipts
        }

        func request() -> LaneFollowRequest {
            LaneFollowRequest(subject: LaneAdoptAsBaselineTests.subject, ownerGeneration: 1, cursor: replica.cursor)
        }

        mutating func publish() async -> [LaneReceipt] {
            let frames = publisher.publish(await LaneCapturer.list(root: repo.root), now: Stream.at)["owner"] ?? []
            return pump(frames)
        }
    }

    /// The common ancestor (`base`), the guest's checkout (`guest`, the publisher's tree) and the
    /// owner's worktree (`owner`). The replica's baseline is `base`'s entries.
    static func setUp(
        base: [String: String], guest: [String: String], owner: [String: String]
    ) async throws -> Setup {
        let repo = try await GitTestRepo()
        let container = URL(fileURLWithPath: repo.container)
        let baseTree = container.appendingPathComponent("base")
        for (path, text) in base { try repo.write(path, text, in: baseTree.path) }
        try repo.write("README.md", "# test repo\n", in: baseTree.path)
        for (path, text) in guest { try repo.write(path, text) }
        let ownerTree = container.appendingPathComponent("owner")
        try FileManager.default.createDirectory(at: ownerTree, withIntermediateDirectories: true)
        for (path, text) in owner { try repo.write(path, text, in: ownerTree.path) }
        try repo.write("README.md", "# test repo\n", in: ownerTree.path)

        var baseline = LaneCapturer(root: baseTree.path, key: Stream.key)
        baseline.seed(await LaneCapturer.list(root: baseTree.path))
        var publisher = LanePublisher(
            subject: subject, writerDeviceID: "grantor", ownerGeneration: 1, sealer: Stream.sealer,
            capturer: LaneCapturer(root: repo.root, key: Stream.key), log: LaneOpLog(epoch: 300))
        publisher.seed(await LaneCapturer.list(root: repo.root))
        let parkRoot = container.appendingPathComponent("parked")
        let replica = LaneReplica(
            subject: subject, treeRoot: ownerTree,
            stateRoot: container.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: container.appendingPathComponent("chunks")),
            options: LaneReplicaOptions(parkRoot: parkRoot))
        replica.adoptBaseline(baseline.entries.mapValues { $0 as LaneEntry? }, replacing: true)
        return Setup(
            repo: repo, publisher: publisher, replica: replica, ownerTree: ownerTree,
            parkRoot: parkRoot)
    }

    @Test func aFirstResetIsAdoptedThreeWaysAndWritesNothingTheLaneDidNotChange() async throws {
        var setup = try await Self.setUp(
            base: [
                "same.txt": "same\n", "guest-only.txt": "base\n", "owner-only.txt": "base\n",
                "both.txt": "base\n", "gone.txt": "base\n", "owner-deleted.txt": "base\n",
            ],
            guest: [
                "same.txt": "same\n", "guest-only.txt": "guest\n", "owner-only.txt": "base\n",
                "both.txt": "guest\n", "new.txt": "new\n", "owner-deleted.txt": "guest edit\n",
            ],
            owner: [
                "same.txt": "same\n", "guest-only.txt": "base\n", "owner-only.txt": "mine\n",
                "both.txt": "mine\n", "gone.txt": "base\n",
            ])
        defer { setup.repo.cleanup() }
        let receipts = setup.pump(
            setup.publisher.attach(peer: "owner", request: setup.request(), now: Stream.at))
        #expect(receipts.contains { $0.completedReset })
        #expect(setup.replica.cursor == LaneCursor(epoch: 300, opSeq: 0))

        // The lane's own changes are written; the owner's own change stays.
        #expect(setup.owner("guest-only.txt") == "guest\n")
        #expect(setup.owner("new.txt") == "new\n")
        #expect(setup.owner("gone.txt") == nil)
        #expect(setup.owner("owner-only.txt") == "mine\n")
        #expect(setup.owner("same.txt") == "same\n")

        // Both changed: the owner's version stays and the guest's is parked, set aside whole.
        let parked = receipts.flatMap(\.parked).sorted { $0.path < $1.path }
        #expect(parked.map(\.path) == ["both.txt", "owner-deleted.txt"])
        #expect(setup.owner("both.txt") == "mine\n")
        #expect(setup.owner("owner-deleted.txt") == nil, "the owner's removal stands")
        #expect(parked.map { setup.aside($0) } == ["guest\n", "guest edit\n"])
        #expect(parked.allSatisfy { $0.opSeq == 0 }, "carried by the reset at op 0")
        // The lane's version is the baseline now: the lane's tree, as if applied.
        #expect(setup.replica.treeID == setup.publisher.treeID)
        #expect(receipts.reduce(0) { $0 + $1.filesWritten } == 3)
        // Nothing half-written anywhere.
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: setup.ownerTree.path)
            .filter { $0.contains(".lane-") }
        #expect(leftovers.isEmpty)
    }

    @Test func laterOpsParkOnlyWhatCollidesAndApplyTheRest() async throws {
        var setup = try await Self.setUp(
            base: ["a.txt": "base\n", "b.txt": "base\n", "c.txt": "base\n"],
            guest: ["a.txt": "base\n", "b.txt": "base\n", "c.txt": "base\n"],
            owner: ["a.txt": "base\n", "b.txt": "base\n", "c.txt": "base\n"])
        defer { setup.repo.cleanup() }
        setup.pump(setup.publisher.attach(peer: "owner", request: setup.request(), now: Stream.at))
        #expect(setup.replica.cursor != nil)

        // The owner edits a.txt (not yet published); the guest writes a.txt and b.txt and deletes
        // c.txt, which the owner also edited.
        try setup.writeOwner("a.txt", "owner\n")
        try setup.writeOwner("c.txt", "owner c\n")
        try setup.repo.write("a.txt", "guest a\n")
        try setup.repo.write("b.txt", "guest b\n")
        try FileManager.default.removeItem(atPath: setup.repo.root + "/c.txt")
        let receipts = await setup.publish()
        #expect(setup.replica.cursor?.opSeq == setup.publisher.cursor.opSeq, "the cursor moves on")
        #expect(setup.owner("b.txt") == "guest b\n", "no collision: applied")
        #expect(setup.owner("a.txt") == "owner\n")
        #expect(setup.owner("c.txt") == "owner c\n")
        let parked = receipts.flatMap(\.parked).sorted { $0.path < $1.path }
        #expect(parked.map(\.path) == ["a.txt", "c.txt"])
        #expect(setup.aside(parked[0]) == "guest a\n")
        #expect(parked[1].entry == nil && parked[1].aside == nil, "a parked removal keeps nothing aside")
        #expect(parked.allSatisfy { $0.opSeq > 0 })

        // The guest writes a.txt again: still the owner's edit in the way, parked again.
        try setup.repo.write("a.txt", "guest a2\n")
        let again = await setup.publish().flatMap(\.parked)
        #expect(again.map(\.path) == ["a.txt"])
        #expect(setup.owner("a.txt") == "owner\n")

        // The owner's edit reaches the baseline (the caller saw the guest's checkout take it):
        // a guest write after it is based on it and applies.
        let ownerA = try #require(Self.entry(of: setup.ownerTree, "a.txt"))
        setup.replica.adoptBaseline(["a.txt": ownerA])
        try setup.repo.write("a.txt", "guest a3\n")
        #expect(await setup.publish().flatMap(\.parked).isEmpty)
        #expect(setup.owner("a.txt") == "guest a3\n")
    }

    @Test func aRenameOverTheOwnersVersionParksTheDestination() async throws {
        var setup = try await Self.setUp(
            base: ["old.txt": "moved\n"], guest: ["old.txt": "moved\n"],
            owner: ["old.txt": "moved\n", "new.txt": "owner made this\n"])
        defer { setup.repo.cleanup() }
        setup.pump(setup.publisher.attach(peer: "owner", request: setup.request(), now: Stream.at))
        // Neither the base nor the guest has new.txt: the owner's file is the owner's change.
        #expect(setup.owner("new.txt") == "owner made this\n")

        try FileManager.default.moveItem(
            atPath: setup.repo.root + "/old.txt", toPath: setup.repo.root + "/new.txt")
        let parked = await setup.publish().flatMap(\.parked)
        #expect(setup.owner("old.txt") == nil, "the source was the lane's version: removed")
        #expect(setup.owner("new.txt") == "owner made this\n")
        #expect(parked.map(\.path) == ["new.txt"])
        #expect(parked.first.map { setup.aside($0) } == "moved\n")
    }

    @Test func offByDefault() {
        #expect(LaneReplicaOptions().parkRoot == nil)
        #expect(LaneReplicaOptions(journal: true) == LaneReplicaOptions(journal: true, parkRoot: nil))
    }

    static func entry(of root: URL, _ path: String) -> LaneEntry? {
        var capturer = LaneCapturer(root: root.path, key: Stream.key)
        capturer.seed(LaneListing(paths: [path], base: nil, scope: nil))
        return capturer.entries[path]
    }
}
