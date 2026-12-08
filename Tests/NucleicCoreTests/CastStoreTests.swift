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
