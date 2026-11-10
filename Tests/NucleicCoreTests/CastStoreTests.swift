import Foundation
import GRDB
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import NucleicCore

/// The cast table (mesh casting, GRDB v27) — seq assignment, compaction, retention, and the
/// idempotent-ingest changed-guard that terminates re-forward gossip loops.
@Suite("Cast persistence — in-memory SQLite")
struct CastStoreTests {
    let origin = String(repeating: "aa", count: 32)
    let peer = String(repeating: "bb", count: 32)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    func makeStore() throws -> GRDBMetadataStore {
        try GRDBMetadataStore(path: nil)
    }

    func streamCast(_ seq: UInt64, origin: String? = nil, channel: String = "activity") -> WireCast {
        WireCast(
            originHostID: origin ?? self.origin, channel: channel, castSeq: seq, mode: .stream,
            typeID: "t.v1", payload: Data([UInt8(truncatingIfNeeded: seq)]), sentAt: now)
    }

    @Test func publishAssignsMonotonicSeqPerChannel() async throws {
        let store = try makeStore()
        let first = try await store.publishCast(
            origin: origin, channel: "activity", mode: .stream, key: nil,
            typeID: "t.v1", payload: Data(), deleted: false, sentAt: now)
        let second = try await store.publishCast(
            origin: origin, channel: "activity", mode: .stream, key: nil,
            typeID: "t.v1", payload: Data(), deleted: false, sentAt: now)
        let other = try await store.publishCast(
            origin: origin, channel: "messages", mode: .stream, key: nil,
            typeID: "t.v1", payload: Data(), deleted: false, sentAt: now)
        #expect(first.castSeq == 1)
        #expect(second.castSeq == 2)
        #expect(other.castSeq == 1)  // independent counter per channel

        let tips = try await store.castTips().sorted { $0.channel < $1.channel }
        #expect(tips.map(\.channel) == ["activity", "messages"])
        #expect(tips.first?.tipSeq == 2)
        #expect(tips.first?.floorSeq == 1)
    }

    @Test func stateChannelCompactsToLatestPerKey() async throws {
        let store = try makeStore()
        for i in 1...3 {
            _ = try await store.publishCast(
                origin: origin, channel: "runner.presence", mode: .state, key: "hostA",
                typeID: "p.v1", payload: Data([UInt8(i)]), deleted: false, sentAt: now)
        }
        _ = try await store.publishCast(
            origin: origin, channel: "runner.presence", mode: .state, key: "hostB",
            typeID: "p.v1", payload: Data([9]), deleted: false, sentAt: now)

        let snapshot = try await store.castStateSnapshot(origin: origin, channel: "runner.presence")
        #expect(snapshot.count == 2)  // exactly one row per key
        #expect(snapshot.first(where: { $0.key == "hostA" })?.payload == Data([3]))

        // A `deleted` tombstone becomes the surviving latest value for its key.
        _ = try await store.publishCast(
            origin: origin, channel: "runner.presence", mode: .state, key: "hostA",
            typeID: "p.v1", payload: Data(), deleted: true, sentAt: now)
        let after = try await store.castStateSnapshot(origin: origin, channel: "runner.presence")
        #expect(after.first(where: { $0.key == "hostA" })?.deleted == true)
        #expect(after.count == 2)
    }

    @Test func streamRetentionKeepsNewestMaxEvents() async throws {
        let store = try makeStore()
        // "messages" policy caps at 200 — publish past the cap.
        for _ in 1...205 {
            _ = try await store.publishCast(
                origin: origin, channel: "messages", mode: .stream, key: nil,
                typeID: "m.v1", payload: Data(), deleted: false, sentAt: now)
        }
        let tips = try await store.castTips()
        let tip = try #require(tips.first(where: { $0.channel == "messages" }))
        #expect(tip.tipSeq == 205)
        #expect(tip.floorSeq == 6)  // 200 newest retained; 1...5 swept
    }

    @Test func ingestIsIdempotentAndReturnsOnlyFreshRows() async throws {
        let store = try makeStore()
        let casts = [streamCast(1, origin: peer), streamCast(2, origin: peer)]
        let firstPass = try await store.ingestCasts(casts)
        #expect(firstPass.map(\.castSeq) == [1, 2])
        // The changed-guard: a second delivery inserts nothing ⇒ re-broadcasts nothing.
        let secondPass = try await store.ingestCasts(casts)
        #expect(secondPass.isEmpty)
        // A mixed batch returns only the new row.
        let thirdPass = try await store.ingestCasts([streamCast(2, origin: peer), streamCast(3, origin: peer)])
        #expect(thirdPass.map(\.castSeq) == [3])
    }

    @Test func replaceCastsRebaselinesOneOriginChannel() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts([streamCast(1, origin: peer), streamCast(2, origin: peer)])
        _ = try await store.ingestCasts([streamCast(1, origin: peer, channel: "messages")])
        try await store.replaceCasts(
            origin: peer, channel: "activity", with: [streamCast(9, origin: peer)])
        let activity = try await store.castsAfter(origin: peer, channel: "activity", afterSeq: 0)
        #expect(activity.map(\.castSeq) == [9])
        // The other channel is untouched.
        let messages = try await store.castsAfter(origin: peer, channel: "messages", afterSeq: 0)
        #expect(messages.map(\.castSeq) == [1])
    }

    @Test func removeCastsDropsOneOriginOnly() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts([streamCast(1, origin: peer)])
        _ = try await store.ingestCasts([streamCast(1)])
        try await store.removeCasts(origin: peer)
        #expect(try await store.castsAfter(origin: peer, channel: "activity", afterSeq: 0).isEmpty)
        #expect(try await store.castsAfter(origin: origin, channel: "activity", afterSeq: 0).count == 1)
    }

    @Test func castsAfterServesTheGapInOrder() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts((1...5).map { streamCast($0, origin: peer) })
        let gap = try await store.castsAfter(origin: peer, channel: "activity", afterSeq: 3)
        #expect(gap.map(\.castSeq) == [4, 5])
    }

    /// The launch-time presence seed reads one channel across origins: only that channel's rows
    /// (every origin, tombstones included, ordered by origin then seq), never another channel's.
    @Test func channelSnapshotReturnsOnlyThatChannelsRowsAcrossOrigins() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts(
            (1...4).map { streamCast($0, origin: origin, channel: "activity") }
                + (1...3).map { streamCast($0, origin: peer, channel: "other") }
                + [streamCast(1, origin: peer, channel: "wanted"),
                   streamCast(2, origin: peer, channel: "wanted"),
                   streamCast(1, origin: origin, channel: "wanted")])
        let rows = try await store.castStateSnapshot(channel: "wanted")
        #expect(rows.allSatisfy { $0.channel == "wanted" })
        #expect(rows.map(\.originHostID) == [origin, peer, peer])
        #expect(rows.map(\.castSeq) == [1, 1, 2])
        #expect(try await store.castStateSnapshot(channel: "absent").isEmpty)
    }

    /// The index is proven, not assumed: SQLite's own plan for the channel read names
    /// `idx_cast_channel` (a SEARCH, never a SCAN of `cast_event`), and the index's
    /// (channel, origin_host_id, cast_seq) order serves the ORDER BY without a temp b-tree.
    @Test func channelSnapshotQueryPlanUsesTheChannelIndex() async throws {
        let store = try makeStore()
        let details = try await store.writer.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + GRDBMetadataStore.channelSnapshotSQL,
                arguments: ["runner.presence"]
            ).map { $0["detail"] as String }
        }
        let plan = details.joined(separator: " | ")
        #expect(plan.contains("idx_cast_channel"), "plan: \(plan)")
        #expect(plan.contains("SEARCH cast_event"), "plan: \(plan)")
        #expect(!plan.contains("SCAN cast_event"), "plan: \(plan)")
        #expect(!plan.contains("TEMP B-TREE"), "plan: \(plan)")
    }

    /// The timed read returns exactly the plain read's rows, plus the SQL time measured inside
    /// the read closure (whole milliseconds, never negative); the app-side wrapper reports it and
    /// reports `nil` without a store.
    @Test func timedChannelSnapshotMatchesThePlainReadAndReportsTheSQLTime() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts(
            [streamCast(1, origin: origin, channel: "wanted"),
             streamCast(1, origin: peer, channel: "wanted"),
             streamCast(1, origin: peer, channel: "other")])
        let plain = try await store.castStateSnapshot(channel: "wanted")
        let timed = try await store.castStateSnapshotTimed(channel: "wanted")
        #expect(timed.casts == plain)
        #expect(timed.casts.count == 2)
        #expect(timed.readMilliseconds >= 0)
        let viaAppStore = await AppStore.nodeRunnerPresenceSnapshotTimed(castStore: store)
        #expect(viaAppStore.presence.isEmpty)  // "wanted" is not the runner-presence channel
        #expect(viaAppStore.sqlMilliseconds != nil)
        #expect(await AppStore.nodeRunnerPresenceSnapshotTimed(castStore: nil).sqlMilliseconds == nil)
    }

    /// The reader-queue read (GRDB `asyncRead`, delivered from the reader's own queue) returns
    /// exactly the plain read's rows, with the read body's entry stamped no later than the
    /// delivery, and it is the path the app-side seed takes (its stamps are non-nil).
    @Test func readerQueueChannelSnapshotMatchesThePlainRead() async throws {
        let store = try makeStore()
        _ = try await store.ingestCasts(
            [streamCast(1, origin: origin, channel: "wanted"),
             streamCast(2, origin: origin, channel: "wanted"),
             streamCast(1, origin: peer, channel: "wanted"),
             streamCast(1, origin: peer, channel: "other")])
        let plain = try await store.castStateSnapshot(channel: "wanted")
        let requested = ContinuousClock.now
        let queued = try await store.castStateSnapshotOnReaderQueue(channel: "wanted")
        #expect(queued.casts == plain)
        #expect(queued.casts.count == 3)
        #expect(queued.readMilliseconds >= 0)
        #expect(queued.enteredAt >= requested)
        #expect(queued.deliveredAt >= queued.enteredAt)
        #expect(try await store.castStateSnapshotOnReaderQueue(channel: "absent").casts.isEmpty)

        let viaAppStore = await AppStore.nodeRunnerPresenceSnapshotTimed(castStore: store)
        #expect(viaAppStore.sqlMilliseconds != nil)
        #expect(viaAppStore.enteredAt != nil)
        #expect(viaAppStore.deliveredAt != nil)
        let noStore = await AppStore.nodeRunnerPresenceSnapshotTimed(castStore: nil)
        #expect(noStore.enteredAt == nil && noStore.deliveredAt == nil)
    }

    /// An on-disk (WAL pool) store in its own directory; the caller removes `directory`.
    func makeDiskStore() throws -> (store: GRDBMetadataStore, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cast-store-\(UUID().uuidString)", isDirectory: true)
        let store = try GRDBMetadataStore(path: directory.appendingPathComponent("meta.sqlite").path)
        return (store, directory)
    }

    /// Parks one pool reader per label inside a long read until `gate.releaseAll()`.
    func parkPoolReaders(
        _ store: GRDBMetadataStore, gate: ParkedReaderGate, labels: [String]
    ) -> [Task<Int, Error>] {
        labels.map { label in
            Task { try await store.writer.read(label: label) { _ in gate.park(); return 1 } }
        }
    }

    func waitUntil(_ condition: () -> Bool, seconds: Double = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// The dedicated launch reader returns the pool's rows even with every pool reader (all five)
    /// parked in a long read — the case a pool read cannot survive — and sees a commit made while
    /// they stay parked (WAL: a write never blocks a reader, a reader never blocks the write).
    @Test func launchReaderMatchesThePoolWhileFivePoolReadersAreParked() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.ingestCasts(
            [streamCast(1, origin: origin, channel: "wanted"),
             streamCast(2, origin: origin, channel: "wanted"),
             streamCast(1, origin: peer, channel: "wanted"),
             streamCast(1, origin: peer, channel: "other")])
        let pooled = try await store.castStateSnapshot(channel: "wanted")
        #expect(pooled.count == 3)

        let gate = ParkedReaderGate()
        let parked = parkPoolReaders(store, gate: gate, labels: ["a", "b", "c", "d", "e"])
        #expect(await waitUntil { gate.parkedCount == 5 })
        #expect(store.readMonitor.inFlightLabels().count == 5)

        // Run the read off the test's task so a regression (a read that waits for a pool reader)
        // fails by timeout instead of hanging the suite.
        let outcome = ReadOutcomeBox()
        store.castStateSnapshotOnReaderQueue(channel: "wanted") { outcome.set($0) }
        let finished = await waitUntil({ outcome.value != nil }, seconds: 5)
        if !finished { gate.releaseAll(5) }
        try #require(finished, "the launch read must not wait for a pool reader")
        let seed = try #require(outcome.value).get()
        #expect(seed.casts == pooled)
        #expect(seed.readMilliseconds >= 0)
        #expect(seed.deliveredAt >= seed.enteredAt)

        _ = try await store.ingestCasts([streamCast(3, origin: origin, channel: "wanted")])
        let later = ReadOutcomeBox()
        store.castStateSnapshotOnReaderQueue(channel: "wanted") { later.set($0) }
        #expect(await waitUntil({ later.value != nil }, seconds: 5))
        #expect(try #require(later.value).get().casts.map(\.castSeq) == [1, 2, 3, 1])

        gate.releaseAll(5)
        for task in parked { _ = try await task.value }
        let afterRelease = try await store.castStateSnapshot(channel: "wanted")
        #expect(afterRelease == (try #require(later.value).get().casts))
        #expect(store.readMonitor.inFlightLabels().isEmpty)
    }

    /// A read that waits more than the threshold for a reader logs exactly one notice, naming its
    /// own label and the labels of the reads holding the readers; reads that start at once do not.
    @Test func slowReaderAcquireLogsOneNoticeNamingTheLabels() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notices = NoticeBox()
        store.readMonitor.configure(thresholdMilliseconds: 50, sink: { notices.add($0) })

        let gate = ParkedReaderGate()
        let holders = ["hold-1", "hold-2", "hold-3", "hold-4", "hold-5"]
        let parked = parkPoolReaders(store, gate: gate, labels: holders)
        #expect(await waitUntil { gate.parkedCount == 5 })
        #expect(notices.all.isEmpty)  // the parked reads themselves started at once

        let waiter = Task { try await store.writer.read(label: "waiting-read") { _ in 7 } }
        try await Task.sleep(for: .milliseconds(250))
        #expect(notices.all.isEmpty)  // still waiting: the notice is logged when the read starts
        gate.releaseAll(5)
        #expect(try await waiter.value == 7)
        for task in parked { _ = try await task.value }

        let lines = notices.all
        #expect(lines.count == 1, "notices: \(lines)")
        let line = try #require(lines.first)
        #expect(line.hasPrefix("db read waited "), "notice: \(line)")
        #expect(line.contains(" ms for a reader (label=waiting-read, inFlight="), "notice: \(line)")
        for label in holders { #expect(line.contains(label), "notice: \(line)") }
        let waited = line.dropFirst("db read waited ".count).prefix { $0.isNumber }
        #expect((Int(waited) ?? 0) >= 50, "notice: \(line)")

        _ = try await store.castStateSnapshot(channel: "wanted")
        #expect(notices.all.count == 1)  // an unqueued read adds nothing
        #expect(StoreReadMonitor.noticeText(waited: 1_200, label: "x", inFlight: [])
            == "db read waited 1200 ms for a reader (label=x, inFlight=none)")
        #expect(StoreReadMonitor.noticeText(
            waited: 1_200, label: "x", inFlight: ["1", "2", "3", "4", "5", "6", "7"])
            == "db read waited 1200 ms for a reader (label=x, inFlight=1, 2, 3, 4, 5 (+2 more))")
    }
}

/// Holds readers: each `park()` signals that it is inside its read and blocks until released.
final class ParkedReaderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var parked = 0
    private let release = DispatchSemaphore(value: 0)

    func park() {
        lock.lock()
        parked += 1
        lock.unlock()
        _ = release.wait(timeout: .now() + 30)
    }

    var parkedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return parked
    }

    func releaseAll(_ count: Int) {
        for _ in 0..<count { release.signal() }
    }
}

final class ReadOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<CastStateSnapshotRead, Error>?

    func set(_ result: Result<CastStateSnapshotRead, Error>) {
        lock.lock()
        stored = result
        lock.unlock()
    }

    var value: Result<CastStateSnapshotRead, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class NoticeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
