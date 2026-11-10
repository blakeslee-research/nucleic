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

// MARK: - Read lanes and the aggregated slow-read notice (Canary 1040 launch regression)

/// The Canary 1040 launch put node start's one `allActiveTransfers()` read 17.5 s behind ~2,200
/// queued `loadSessions(projectID:)` reads: GRDB serves pool readers first-in-first-out. These pin
/// the reserved lane (launch-critical reads, and interactive reads overtaking lower-priority
/// work), equal-priority FIFO, the notice aggregation, and the decode-outside-the-reader reads.
@Suite("Store read lanes and the slow-read notice", .serialized)
struct StoreReadLaneTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    func makeDiskStore() throws -> (store: GRDBMetadataStore, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("read-lanes-\(UUID().uuidString)", isDirectory: true)
        let store = try GRDBMetadataStore(path: directory.appendingPathComponent("meta.sqlite").path)
        return (store, directory)
    }

    func waitUntil(_ condition: () -> Bool, seconds: Double = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// One pool reader per label, parked inside its read until `gate.releaseAll`.
    func parkPoolReaders(
        _ store: GRDBMetadataStore, gate: ParkedReaderGate, labels: [String],
        priority: TaskPriority
    ) -> [Task<Int, Error>] {
        labels.map { label in
            Task(priority: priority) {
                try await store.writer.read(label: label) { _ in gate.park(); return 1 }
            }
        }
    }

    /// `count` quick reads under one label, each queued for a pool reader.
    func queueQuickReads(
        _ store: GRDBMetadataStore, label: String, count: Int, priority: TaskPriority
    ) -> [Task<Int, Error>] {
        (0..<count).map { _ in
            Task(priority: priority) {
                try await store.writer.read(label: label) { db in
                    try Int.fetchOne(db, sql: "SELECT 1") ?? 0
                }
            }
        }
    }

    func makeProject() -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo",
            defaultBranch: "main", defaultBackend: .claudeCode,
            worktreeBase: nil, setupScript: nil, setupPolicy: .warn, createdAt: now)
    }

    func makeSession(projectID: ProjectID, updatedAt: Date) -> Session {
        Session(
            id: .generate(), projectID: projectID, backend: .claudeCode,
            backendSessionID: "be-1", title: "fix bug", status: .running,
            worktreePath: "/wt/x", branch: "nucleic/fix-bug", baseSHA: "abc123",
            model: "opus", effort: "high", lastSeq: 7, transcriptPath: "/t/x.jsonl",
            diffStat: DiffStat(filesChanged: 2, added: 10, removed: 3), ahead: 1, behind: 0,
            createdAt: now, updatedAt: updatedAt)
    }

    /// The case the soak hit, without marking anything: every pool reader held and 40 more reads
    /// queued, all at background priority; an ordinary read from a user-initiated task (a plain
    /// `writer.read`, then a real store method) completes while they all stay queued.
    @Test func aUserInitiatedReadOvertakesAPoolSaturatedByLowPriorityReads() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = makeProject()
        try await store.saveProject(project)
        let session = makeSession(projectID: project.id, updatedAt: now)
        try await store.saveSession(session)

        let gate = ParkedReaderGate()
        let parked = parkPoolReaders(
            store, gate: gate, labels: (1...5).map { "bg-\($0)" }, priority: .background)
        #expect(await waitUntil { gate.parkedCount == 5 })
        let queued = queueQuickReads(store, label: "bg-queued", count: 40, priority: .background)
        #expect(await waitUntil { store.readMonitor.poolReadsOutstanding == 45 })
        #expect(store.readMonitor.lowPriorityPoolReadsOutstanding == 45)
        #expect(store.writer.lane(for: .automatic, lowPriority: false) == .reserved)
        #expect(store.writer.lane(for: .automatic, lowPriority: true) == .pool)

        let answer = LaneTestBox<Int>()
        let sessions = LaneTestBox<[Session]>()
        let interactive = Task(priority: .userInitiated) {
            answer.set(try await store.writer.read(label: "interactive") { db in
                try Int.fetchOne(db, sql: "SELECT 42") ?? 0
            })
            sessions.set(try await store.loadSessions(projectID: project.id))
        }
        let finished = await waitUntil({ sessions.value != nil }, seconds: 5)
        if !finished { gate.releaseAll(5) }
        try #require(finished, "a user-initiated read must not queue behind background reads")
        #expect(answer.value == 42)
        #expect(sessions.value == [session])
        // Overtaken, not drained: the background reads were all still parked or queued.
        #expect(gate.parkedCount == 5)
        #expect(store.readMonitor.poolReadsOutstanding == 45)

        gate.releaseAll(5)
        for task in parked { _ = try await task.value }
        for task in queued { _ = try await task.value }
        try await interactive.value
        #expect(store.readMonitor.poolReadsOutstanding == 0)
        #expect(store.readMonitor.lowPriorityPoolReadsOutstanding == 0)
        #expect(store.readMonitor.inFlightLabels().isEmpty)
    }

    /// Node start's and the quarantine pass's reads are marked for the reserved lane and complete
    /// with every pool reader held, whatever their priority. Five *same-priority* holders do not
    /// push an ordinary read onto the lane: among equals the pool stays first-in-first-out.
    @Test func launchCriticalReadsTakeTheReservedLaneAndEqualPriorityStaysFIFO() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ParkedReaderGate()
        let parked = parkPoolReaders(
            store, gate: gate, labels: (1...5).map { "ui-\($0)" }, priority: .userInitiated)
        #expect(await waitUntil { gate.parkedCount == 5 })
        #expect(store.readMonitor.lowPriorityPoolReadsOutstanding == 0)
        #expect(store.writer.lane(for: .automatic, lowPriority: false) == .pool)
        #expect(store.writer.lane(for: .reserved, lowPriority: true) == .reserved)

        let done = LaneTestBox<Int>()
        let launchReads = Task(priority: .background) {
            let transfers = try await store.allActiveTransfers()
            let bindings = try await store.hydrangeaNamespaceBindings()
            _ = try? await store.pendingProjectKeyCredentialTombstone()
            _ = try? await store.projectKeyMaterialCleanupPending()
            done.set(transfers.count + bindings.count)
        }
        let finished = await waitUntil({ done.value != nil }, seconds: 5)
        if !finished { gate.releaseAll(5) }
        try #require(finished, "launch-critical reads must not wait for a pool reader")
        #expect(done.value == 0)

        gate.releaseAll(5)
        for task in parked { _ = try await task.value }
        try await launchReads.value
        #expect(store.readMonitor.poolReadsOutstanding == 0)
    }

    /// Twelve reads under one label wait behind five held readers: one detailed line (the first,
    /// naming the holders captured by the shared threshold timer, with its lane) and, when the
    /// window closes, one summary with the count and the largest wait — never twelve lines.
    @Test func slowReadNoticesAggregateToOneLinePerLabelPerWindow() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notices = NoticeBox()
        store.readMonitor.configure(
            thresholdMilliseconds: 20, windowMilliseconds: 400, sink: { notices.add($0) })

        let gate = ParkedReaderGate()
        let holders = (1...5).map { "hold-\($0)" }
        let parked = parkPoolReaders(store, gate: gate, labels: holders, priority: .background)
        #expect(await waitUntil { gate.parkedCount == 5 })
        let flood = queueQuickReads(store, label: "flood", count: 12, priority: .background)
        #expect(await waitUntil { store.readMonitor.poolReadsOutstanding == 17 })
        try await Task.sleep(for: .milliseconds(120))
        #expect(notices.all.isEmpty)  // still waiting: lines are logged when reads start
        gate.releaseAll(5)
        for task in parked { _ = try await task.value }
        for task in flood { _ = try await task.value }

        let detailed = notices.all.filter { $0.hasPrefix("db read waited ") }
        #expect(detailed.count == 1, "notices: \(notices.all)")
        let line = try #require(detailed.first)
        #expect(line.contains(" ms for a reader (label=flood, inFlight="), "notice: \(line)")
        #expect(line.hasSuffix(" lane=pool"), "notice: \(line)")
        for label in holders { #expect(line.contains(label), "notice: \(line)") }

        #expect(await waitUntil({
            notices.all.contains { $0.hasPrefix("db read waited: label=flood lane=pool count=12 max=") }
        }, seconds: 5), "notices: \(notices.all)")
        let summaries = notices.all.filter { $0.hasPrefix("db read waited: ") }
        #expect(summaries.count == 1, "notices: \(notices.all)")
        #expect(summaries.first?.hasSuffix(" window=400ms") == true)
        #expect(notices.all.count == 2)

        #expect(StoreReadMonitor.summaryText(
            label: "loadSessions(projectID:)", lane: .pool, count: 2_230, maxWaited: 17_546,
            windowMilliseconds: 10_000)
            == "db read waited: label=loadSessions(projectID:) lane=pool count=2230 max=17546 window=10s")
        #expect(StoreReadMonitor.noticeText(
            waited: 1_017, label: "x", inFlight: ["a"], lane: .reserved)
            == "db read waited 1017 ms for a reader (label=x, inFlight=a) lane=reserved")
    }

    /// The flood's read now copies rows inside the reader and decodes after it: same sessions,
    /// same newest-first order, for one project and for all.
    @Test func sessionReadsDecodeOutsideTheReaderWithTheSameResult() async throws {
        let (store, directory) = try makeDiskStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = makeProject()
        let other = makeProject()
        try await store.saveProject(project)
        try await store.saveProject(other)
        let older = makeSession(projectID: project.id, updatedAt: now)
        let newer = makeSession(projectID: project.id, updatedAt: now.addingTimeInterval(60))
        let elsewhere = makeSession(projectID: other.id, updatedAt: now.addingTimeInterval(30))
        for session in [older, newer, elsewhere] { try await store.saveSession(session) }

        #expect(try await store.loadSessions(projectID: project.id) == [newer, older])
        #expect(try await store.loadSessions(projectID: other.id) == [elsewhere])
        #expect(try await store.loadAllSessions() == [newer, elsewhere, older])
        #expect(store.readMonitor.poolReadsOutstanding == 0)
    }
}

/// The archived-worktree sweep's retire catch-up answers `sessions(for:)` from its own snapshot
/// (the node's `retentionInventory()` asks once per project for every archived chat); every other
/// caller still reads the database.
@MainActor
@Suite("AppStore — retire catch-up session snapshot", .serialized, .isolatedContainerSettings)
struct RetireCatchUpSnapshotTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func sessionsForAnswersFromTheCatchUpSnapshotOnlyInsideItsScope() async throws {
        let database = try GRDBMetadataStore(path: nil)
        let transcripts = FileManager.default.temporaryDirectory
            .appendingPathComponent("retire-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: transcripts) }
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(now: { [now] in now }),
            transcriptsDir: transcripts, now: { [now] in now }
        ) { _ in ScriptedBackend { _, _ in } }

        let lanes = StoreReadLaneTests()
        let project = lanes.makeProject()
        try await database.saveProject(project)
        let stored = lanes.makeSession(projectID: project.id, updatedAt: now)
        try await database.saveSession(stored)
        let snapshotOnly = lanes.makeSession(projectID: project.id, updatedAt: now)

        #expect(await store.sessions(for: project.id) == [stored])
        let inside = await AppStore.RetireCatchUpScope.$sessionsByProject.withValue(
            [project.id: [snapshotOnly]]
        ) {
            await store.sessions(for: project.id)
        }
        #expect(inside == [snapshotOnly])
        let absent = await AppStore.RetireCatchUpScope.$sessionsByProject.withValue([:]) {
            await store.sessions(for: project.id)
        }
        #expect(absent.isEmpty)
        // Outside the scope it is the database again.
        #expect(await store.sessions(for: project.id) == [stored])
    }
}

final class LaneTestBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    func set(_ value: Value) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Value? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
