import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import NucleicCore

// A3 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md: the bounded, persistent proxy health log.
// Time is a fake the tests advance by hand, the scheduler runs only what a test releases, and
// storage is either a scripted fake (failure injection) or real files in a temp directory.

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000

    var seconds: TimeInterval { lock.withLock { Double(nanos - 1_000_000_000) / 1e9 } }

    func advance(_ seconds: TimeInterval) { lock.withLock { nanos += UInt64(seconds * 1e9) } }

    var clock: ProxyHealthClock {
        ProxyHealthClock(
            wall: { [self] in Date(timeIntervalSince1970: 1_792_000_000 + seconds) },
            monotonicNanos: { [self] in lock.withLock { nanos } })
    }
}

private final class ManualScheduler: ProxyHealthScheduling, @unchecked Sendable {
    private struct Item {
        var due: TimeInterval
        var work: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let time: FakeClock
    private var items: [Item] = []
    private(set) var delays: [TimeInterval] = []

    init(_ time: FakeClock) { self.time = time }

    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        lock.withLock {
            items.append(Item(due: time.seconds + delay, work: work))
            delays.append(delay)
        }
    }

    var pending: Int { lock.withLock { items.count } }

    /// Run everything due now, including work that schedules more due work.
    func runDue() {
        while true {
            let next: Item? = lock.withLock {
                guard let index = items.indices.filter({ items[$0].due <= time.seconds })
                    .min(by: { items[$0].due < items[$1].due })
                else { return nil }
                return items.remove(at: index)
            }
            guard let next else { return }
            next.work()
        }
    }

    func advance(_ seconds: TimeInterval) {
        time.advance(seconds)
        runDue()
    }
}

private final class ScriptedStorage: ProxyHealthStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var size = 0
    private var chunks: [(data: Data, sync: Bool)] = []
    private var failure: ProxyHealthStorageError?
    private(set) var rotations = 0

    func fail(with error: ProxyHealthStorageError?) { lock.withLock { failure = error } }

    func activeFileSize() throws -> Int { lock.withLock { size } }

    func append(_ data: Data, sync: Bool) throws {
        try lock.withLock {
            if let failure { throw failure }
            chunks.append((data, sync))
            size += data.count
        }
    }

    func rotate(maxFiles: Int) throws {
        lock.withLock {
            rotations += 1
            size = 0
        }
    }

    var syncFlags: [Bool] { lock.withLock { chunks.map(\.sync) } }
    var writes: Int { lock.withLock { chunks.count } }

    var records: [[String: Any]] {
        lock.withLock {
            chunks.flatMap { chunk in
                String(decoding: chunk.data, as: UTF8.self).split(separator: "\n").compactMap {
                    (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
                }
            }
        }
    }
}

private let testIdentity = ProxyHealthIdentity(bootID: "boot-1", instanceID: "instance-1", pid: 4242)

private struct Rig {
    let log: ProxyHealthLog
    let time: FakeClock
    let scheduler: ManualScheduler
    let storage: ScriptedStorage
}

private func makeRig(_ configure: (inout ProxyHealthConfiguration) -> Void = { _ in }) -> Rig {
    let time = FakeClock()
    let scheduler = ManualScheduler(time)
    let storage = ScriptedStorage()
    var configuration = ProxyHealthConfiguration(directory: URL(fileURLWithPath: "/nonexistent"))
    configure(&configuration)
    let log = ProxyHealthLog(
        configuration: configuration, identity: testIdentity, clock: time.clock, scheduler: scheduler,
        storage: storage)
    return Rig(log: log, time: time, scheduler: scheduler, storage: storage)
}

private func event(
    _ name: String = "probe", stream: String? = "s", outcome: ProxyHealthOutcome = .info,
    container: String? = "nucleic-control", recordClass: ProxyHealthRecordClass = .transition,
    detail: String? = nil, numbers: [String: Int64] = [:]
) -> ProxyHealthEvent {
    ProxyHealthEvent(
        source: .hostProbe, event: name, stream: stream, outcome: outcome, container: container,
        generation: 7, phase: "http", durationMillis: 12, numbers: numbers, detail: detail,
        recordClass: recordClass)
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "proxy-health-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

final class ProxyHealthLogTests: XCTestCase {
    // MARK: Schema

    func testRecordCarriesTheVersionedIdentityAndTypedFields() {
        let rig = makeRig()
        rig.log.record(event("listener-open", stream: "listener", outcome: .ok, numbers: ["leases": 2]))
        rig.log.flush()
        let record = rig.storage.records.first
        XCTAssertEqual(record?["v"] as? Int, 1)
        XCTAssertEqual(record?["seq"] as? Int, 1)
        XCTAssertEqual(record?["kind"] as? String, "event")
        XCTAssertEqual(record?["boot"] as? String, "boot-1")
        XCTAssertEqual(record?["instance"] as? String, "instance-1")
        XCTAssertEqual(record?["pid"] as? Int, 4242)
        XCTAssertEqual(record?["source"] as? String, "host-probe")
        XCTAssertEqual(record?["stream"] as? String, "listener")
        XCTAssertEqual(record?["event"] as? String, "listener-open")
        XCTAssertEqual(record?["outcome"] as? String, "ok")
        XCTAssertEqual(record?["container"] as? String, "nucleic-control")
        XCTAssertEqual(record?["generation"] as? Int, 7)
        XCTAssertEqual(record?["phase"] as? String, "http")
        XCTAssertEqual(record?["duration_ms"] as? Int, 12)
        XCTAssertEqual((record?["num"] as? [String: Int])?["leases"], 2)
        XCTAssertEqual(record?["mono_ms"] as? Int, 0)
        // 1_792_000_000 s after the epoch.
        XCTAssertEqual(record?["ts"] as? String, "2026-10-14T17:46:40.000Z")
    }

    func testTimestampsAreUTCMillisecondsAcrossTheCalendar() {
        let cases: [(TimeInterval, String)] = [
            (0, "1970-01-01T00:00:00.000Z"),
            (951_782_400.5, "2000-02-29T00:00:00.500Z"),
            (1_709_251_199.999, "2024-02-29T23:59:59.999Z"),
            (4_102_444_800, "2100-01-01T00:00:00.000Z"),
        ]
        for (seconds, expected) in cases {
            XCTAssertEqual(ProxyHealthLog.timestamp(Date(timeIntervalSince1970: seconds)), expected)
        }
    }

    func testMonotonicTimeAdvancesWithTheClockAndNumbersAreBounded() {
        let rig = makeRig { $0.maxNumbers = 3 }
        rig.log.record(event(stream: "a"))
        rig.time.advance(2.5)
        rig.log.record(
            event(
                stream: "b",
                numbers: ["z": 1, "a": Int64.max, "b": Int64.min, "c": 3, "d": 4]))
        rig.log.flush()
        let records = rig.storage.records
        XCTAssertEqual(records.map { $0["mono_ms"] as? Int }, [0, 2500])
        let numbers = records[1]["num"] as? [String: Int]
        XCTAssertEqual(numbers?.count, 3, "at most maxNumbers keys")
        XCTAssertEqual(numbers?["a"], 9_007_199_254_740_991)
        XCTAssertEqual(numbers?["b"], -9_007_199_254_740_991)
    }

    func testEveryLineIsOneRecordAndSequenceNumbersExposeGaps() {
        let rig = makeRig { $0.rateLimitBurst = 2 }
        for _ in 0..<5 { rig.log.record(event()) }
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.map { $0["seq"] as? Int }, [1, 2])
        rig.time.advance(61)
        rig.log.record(event())
        rig.log.flush()
        let last = rig.storage.records.last
        XCTAssertEqual(last?["seq"] as? Int, 3)
        XCTAssertEqual((last?["rl"] as? [String: Any])?["suppressed_before"] as? Int, 3)
    }

    // MARK: Durability classes

    func testTransitionsAreScheduledAtOnceAndSyncedWhileCountersWaitTheFlushInterval() {
        let rig = makeRig()
        rig.log.record(event(stream: "c", recordClass: .counter))
        XCTAssertEqual(rig.scheduler.delays, [5], "a counter waits the flush interval")
        XCTAssertEqual(rig.storage.writes, 0, "record never writes on the caller")
        rig.scheduler.advance(4)
        XCTAssertEqual(rig.storage.writes, 0)
        rig.scheduler.advance(1)
        XCTAssertEqual(rig.storage.syncFlags, [false], "counters are written, not fsynced")

        rig.log.record(event(stream: "t", outcome: .failure))
        XCTAssertEqual(rig.scheduler.delays.last, 0, "a transition is scheduled for the next turn")
        rig.scheduler.runDue()
        XCTAssertEqual(rig.storage.syncFlags, [false, true], "transitions are fsynced")
    }

    func testACounterRidesInTheSameWriteAsALaterTransition() {
        let rig = makeRig()
        rig.log.record(event(stream: "c", recordClass: .counter))
        rig.log.record(event(stream: "t", outcome: .failure))
        rig.scheduler.runDue()
        XCTAssertEqual(rig.storage.writes, 1)
        XCTAssertEqual(rig.storage.syncFlags, [true])
        XCTAssertEqual(rig.storage.records.count, 2)
    }

    func testADisabledLogDiscardsAtOnce() {
        let time = FakeClock()
        let scheduler = ManualScheduler(time)
        let log = ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: URL(fileURLWithPath: "/nonexistent")),
            identity: testIdentity, clock: time.clock, scheduler: scheduler, storage: nil)
        log.record(event(outcome: .failure))
        log.startSummaries()
        XCTAssertFalse(log.isEnabled)
        XCTAssertEqual(scheduler.pending, 0)
        XCTAssertEqual(log.statistics.enqueued, 0)
    }

    // MARK: Rate limits and summaries

    func testRateLimitIsPerKeyAndPerWindowOnTheFakeClock() {
        let rig = makeRig { $0.rateLimitBurst = 5 }
        for _ in 0..<20 { rig.log.record(event(stream: "lease")) }
        for _ in 0..<3 { rig.log.record(event(stream: "other")) }
        rig.log.flush()
        let byStream = Dictionary(grouping: rig.storage.records, by: { $0["stream"] as? String })
        XCTAssertEqual(byStream["lease"]?.count, 5)
        XCTAssertEqual(byStream["other"]?.count, 3, "another stream has its own allowance")
        XCTAssertEqual(rig.log.statistics.rateLimited, 15)

        rig.time.advance(59)
        rig.log.record(event(stream: "lease"))
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.filter { $0["stream"] as? String == "lease" }.count, 5)
        rig.time.advance(2)
        rig.log.record(event(stream: "lease"))
        rig.log.flush()
        let reopened = rig.storage.records.filter { $0["stream"] as? String == "lease" }.last
        XCTAssertEqual((reopened?["rl"] as? [String: Any])?["suppressed_before"] as? Int, 16)
    }

    func testFirstFailureAndRecoveryAreKeptWhenTheWindowIsExhausted() {
        let rig = makeRig { $0.rateLimitBurst = 3 }
        for _ in 0..<5 { rig.log.record(event(outcome: .ok, recordClass: .counter)) }
        rig.time.advance(10)
        rig.log.record(event(outcome: .failure, detail: "code=connect-refused"))
        for _ in 0..<30 {
            rig.time.advance(1)
            rig.log.record(event(outcome: .failure, detail: "code=connect-refused"))
        }
        rig.time.advance(1)
        rig.log.record(event(outcome: .ok, recordClass: .counter))
        rig.log.flush()

        let records = rig.storage.records
        let failures = records.filter { $0["outcome"] as? String == "failure" }
        XCTAssertEqual(failures.count, 1, "only the first failure of the streak survives the limit")
        let firstFailureTimestamp = (failures[0]["rl"] as? [String: Any])?["first_failure_ts"] as? String
        XCTAssertEqual(firstFailureTimestamp, "2026-10-14T17:46:50.000Z")

        let recovery = records.last
        XCTAssertEqual(recovery?["outcome"] as? String, "recovered", "an ok after a failure is a recovery")
        let limit = recovery?["rl"] as? [String: Any]
        XCTAssertEqual(limit?["streak"] as? Int, 31)
        XCTAssertEqual(limit?["first_failure_ts"] as? String, firstFailureTimestamp)
        XCTAssertEqual(limit?["down_ms"] as? Int, 31_000)
        XCTAssertEqual(limit?["last_recovery_ts"] as? String, "2026-10-14T17:47:21.000Z")
        XCTAssertEqual(limit?["suppressed_before"] as? Int, 30)
    }

    func testPeriodicSummariesCarryCountsAndRetainTheStreak() {
        let rig = makeRig { $0.rateLimitBurst = 1 }
        rig.log.record(event(outcome: .ok, recordClass: .counter))
        rig.time.advance(1)
        rig.log.record(event(outcome: .failure))
        rig.time.advance(1)
        rig.log.record(event(outcome: .failure))
        rig.log.tick()
        rig.log.flush()

        var summaries = rig.storage.records.filter { $0["kind"] as? String == "summary" && $0["event"] as? String == "stream-summary" }
        XCTAssertEqual(summaries.count, 1)
        var numbers = summaries[0]["num"] as? [String: Int]
        XCTAssertEqual(numbers?["ok"], 1)
        XCTAssertEqual(numbers?["failure"], 2)
        XCTAssertEqual(numbers?["failing_streak"], 2)
        XCTAssertEqual(summaries[0]["outcome"] as? String, "failure")
        XCTAssertNotNil((summaries[0]["rl"] as? [String: Any])?["first_failure_ts"])

        rig.time.advance(1)
        rig.log.record(event(outcome: .ok, recordClass: .counter))
        rig.log.tick()
        rig.log.flush()
        summaries = rig.storage.records.filter { $0["event"] as? String == "stream-summary" }
        XCTAssertEqual(summaries.count, 2)
        numbers = summaries[1]["num"] as? [String: Int]
        XCTAssertEqual(numbers?["recovered"], 1)
        XCTAssertNotNil((summaries[1]["rl"] as? [String: Any])?["last_recovery_ts"])
        XCTAssertNotNil((summaries[1]["rl"] as? [String: Any])?["first_failure_ts"], "the streak is retained")

        // A quiet stream is dropped after its last summary, so the key table stays bounded.
        rig.log.tick()
        rig.log.tick()
        XCTAssertEqual(rig.log.statistics.trackedKeys, 0)
    }

    func testExactlyOneSummaryTimerAndItStopsWhenAsked() {
        let rig = makeRig { $0.summaryInterval = 60 }
        rig.log.startSummaries()
        rig.log.startSummaries()
        XCTAssertEqual(rig.scheduler.pending, 1, "one timer however often it is started")
        rig.log.record(event(outcome: .failure))
        rig.scheduler.advance(60)
        XCTAssertEqual(rig.scheduler.pending > 0, true)
        rig.scheduler.advance(5)  // the summary is a counter: written within the flush interval
        XCTAssertEqual(rig.storage.records.filter { $0["event"] as? String == "stream-summary" }.count, 1)
        rig.log.stopSummaries()
        rig.scheduler.advance(60)
        rig.scheduler.advance(60)
        XCTAssertEqual(rig.scheduler.pending, 0, "a stopped timer does not re-arm")
        XCTAssertFalse(rig.log.summariesRunning)
    }

    func testTheKeyTableIsBoundedAndOverflowIsCounted() {
        let rig = makeRig { $0.maxKeys = 4 }
        for index in 0..<20 { rig.log.record(event(stream: "stream-\(index)")) }
        let statistics = rig.log.statistics
        XCTAssertLessThanOrEqual(statistics.trackedKeys, 5)
        XCTAssertEqual(statistics.keyOverflows, 16)
    }

    // MARK: Bounds

    func testTheQueueIsBoundedAndCountersYieldToTransitions() {
        let rig = makeRig {
            $0.maxQueuedRecords = 8
            $0.maxKeys = 1000
        }
        rig.storage.fail(with: .writeFailed(errno: ENOSPC))
        for index in 0..<8 { rig.log.record(event(stream: "c\(index)", recordClass: .counter)) }
        XCTAssertEqual(rig.log.statistics.queuedRecords, 8)
        for index in 0..<4 { rig.log.record(event(stream: "t\(index)", outcome: .failure)) }
        XCTAssertEqual(rig.log.statistics.queuedRecords, 8, "the queue never exceeds its bound")
        XCTAssertEqual(rig.log.statistics.droppedQueueFull, 4, "four counters made room")
        for index in 0..<50 { rig.log.record(event(stream: "x\(index)", recordClass: .counter)) }
        XCTAssertEqual(rig.log.statistics.queuedRecords, 8)
        XCTAssertEqual(rig.log.statistics.droppedQueueFull, 54)

        rig.storage.fail(with: nil)
        rig.log.flush()
        rig.log.tick()  // the drops reach the file in a log-stats summary
        rig.log.flush()
        let streams = rig.storage.records.compactMap { $0["stream"] as? String }
        XCTAssertEqual(streams.filter { $0.hasPrefix("t") }.count, 4, "every transition survived")
        let stats = rig.storage.records.last { $0["event"] as? String == "log-stats" }
        XCTAssertEqual((stats?["num"] as? [String: Int])?["dropped_queue_full"], 54)
    }

    func testQueueBytesAreBounded() {
        let rig = makeRig {
            $0.maxQueuedBytes = 1500
            $0.maxKeys = 1000
        }
        rig.storage.fail(with: .writeFailed(errno: EIO))
        for index in 0..<40 { rig.log.record(event(stream: "s\(index)")) }
        XCTAssertLessThanOrEqual(rig.log.statistics.queuedBytes, 1500)
        XCTAssertGreaterThan(rig.log.statistics.droppedQueueFull, 0)
    }

    func testAnOversizedRecordLosesItsFreeTextThenIsDropped() {
        let rig = makeRig { $0.maxDetailBytes = 4000; $0.maxRecordBytes = 420 }
        rig.log.record(event(stream: "big", detail: String(repeating: "word ", count: 600)))
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.first?["truncated"] as? Bool, true)
        XCTAssertNil(rig.storage.records.first?["detail"])

        let tiny = makeRig { $0.maxRecordBytes = 40 }
        tiny.log.record(event(stream: "big"))
        tiny.log.flush()
        XCTAssertEqual(tiny.storage.records.count, 0)
        XCTAssertEqual(tiny.log.statistics.droppedTooLarge, 1)
    }

    func testDetailIsCutToItsByteBound() {
        let rig = makeRig { $0.maxDetailBytes = 20 }
        rig.log.record(event(detail: String(repeating: "é", count: 50)))
        rig.log.flush()
        let detail = rig.storage.records.first?["detail"] as? String
        XCTAssertLessThanOrEqual(detail?.utf8.count ?? 99, 20)
        XCTAssertEqual(detail?.isEmpty, false)
    }

    // MARK: Failing writers

    func testAFullDiskNeverThrowsAndRetriesWithBackoffThenRecoversInOrder() {
        let rig = makeRig {
            $0.maxKeys = 100
            $0.maxWriteBackoff = 60
        }
        rig.storage.fail(with: .writeFailed(errno: ENOSPC))
        for index in 0..<5 { rig.log.record(event("e\(index)", stream: "s\(index)", outcome: .failure)) }
        rig.scheduler.runDue()
        XCTAssertEqual(rig.log.statistics.writeFailures, 1)
        XCTAssertEqual(rig.log.statistics.queuedRecords, 5, "a failed batch is kept for the retry")

        // Each retry waits longer than the last, up to the cap.
        var waits: [TimeInterval] = []
        for _ in 0..<3 {
            waits.append(rig.scheduler.delays.last ?? 0)
            rig.scheduler.advance(rig.scheduler.delays.last ?? 0)
        }
        XCTAssertEqual(waits, [2, 4, 8].map { Double($0) }.prefix(3).map { $0 })
        XCTAssertEqual(rig.log.statistics.writeFailures, 4)

        rig.storage.fail(with: nil)
        rig.scheduler.advance(60)
        let events = rig.storage.records.compactMap { $0["event"] as? String }
        XCTAssertEqual(Array(events.prefix(5)), ["e0", "e1", "e2", "e3", "e4"], "nothing lost, order kept")
        XCTAssertTrue(events.contains("log-stats"), "the writer's recovery is itself recorded")
        let stats = rig.storage.records.first { $0["event"] as? String == "log-stats" }
        XCTAssertEqual((stats?["num"] as? [String: Int])?["write_failures"], 4)
    }

    func testRecordStaysFastWhileTheWriterIsFailing() {
        let rig = makeRig { $0.maxKeys = 10_000 }
        rig.storage.fail(with: .openFailed(errno: EACCES))
        let started = Date()
        for index in 0..<2000 { rig.log.record(event(stream: "s\(index)")) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "record never waits on storage")
        XCTAssertEqual(rig.storage.writes, 0)
    }

    func testFlushOnAFailingWriterReturns() {
        let rig = makeRig()
        rig.storage.fail(with: .syncFailed(errno: EIO))
        rig.log.record(event(outcome: .failure))
        rig.log.flush()
        XCTAssertEqual(rig.log.statistics.writeFailures, 1)
        XCTAssertEqual(rig.log.statistics.queuedRecords, 1)
    }

    // MARK: Real files

    func testRotationKeepsTheDiskBoundedAndTheNewestRecords() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let time = FakeClock()
        var configuration = ProxyHealthConfiguration(directory: directory)
        configuration.maxFileBytes = 1500
        configuration.maxFiles = 3
        configuration.maxKeys = 1000
        let log = ProxyHealthLog(
            configuration: configuration, identity: testIdentity, clock: time.clock,
            scheduler: ManualScheduler(time), storage: ProxyHealthFileStorage(directory: directory))
        for index in 0..<60 {
            log.record(event("e\(index)", stream: "s\(index)", detail: "padding padding padding"))
            log.flush()
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(files, ["proxy-health.1.jsonl", "proxy-health.2.jsonl", "proxy-health.jsonl"])
        for file in files {
            let size = try FileManager.default.attributesOfItem(
                atPath: directory.appendingPathComponent(file).path)[.size] as? Int
            XCTAssertLessThanOrEqual(size ?? .max, 1500, file)
        }
        let result = ProxyHealthLogReader.read(directory: directory)
        XCTAssertEqual(result.corruptLines, 0)
        XCTAssertNil(result.tornTail)
        let names = result.lines.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["event"] as? String
        }
        XCTAssertEqual(names.last, "e59", "the newest record is kept")
        XCTAssertFalse(names.contains("e0"), "the oldest rotated away")
        XCTAssertEqual(names, names.sorted { Int($0.dropFirst())! < Int($1.dropFirst())! }, "oldest file first")
        XCTAssertGreaterThan(log.statistics.rotations, 0)
        let permissions = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("proxy-health.jsonl").path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    func testATornFinalRecordIsClosedBeforeTheNextAndSkippedByTheReader() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("proxy-health.jsonl")
        try Data("{\"v\":1,\"event\":\"whole\"}\n{\"v\":1,\"event\":\"torn".utf8).write(to: file)

        let torn = ProxyHealthLogReader.read(directory: directory)
        XCTAssertEqual(torn.lines.count, 1)
        XCTAssertNotNil(torn.tornTail, "a final line without a newline that does not parse is torn")
        XCTAssertEqual(torn.corruptLines, 0)

        let time = FakeClock()
        let log = ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: directory), identity: testIdentity,
            clock: time.clock, scheduler: ManualScheduler(time),
            storage: ProxyHealthFileStorage(directory: directory))
        log.record(event("after"))
        log.flush()

        let healed = ProxyHealthLogReader.read(directory: directory)
        XCTAssertEqual(healed.lines.count, 2, "the whole record and the new one both parse")
        XCTAssertNil(healed.tornTail)
        XCTAssertEqual(healed.corruptLines, 1, "the torn line is isolated on its own line")
        XCTAssertTrue(healed.lines.last?.contains("\"event\":\"after\"") == true)
    }

    func testAnUnwritableDirectoryDoesNotThrowOrBlock() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A file where the directory should be.
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let time = FakeClock()
        let log = ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: blocker), identity: testIdentity,
            clock: time.clock, scheduler: ManualScheduler(time),
            storage: ProxyHealthFileStorage(directory: blocker))
        log.record(event(outcome: .failure))
        log.flush()
        XCTAssertEqual(log.statistics.writeFailures, 1)
        XCTAssertEqual(log.statistics.queuedRecords, 1)
    }

    // MARK: Redaction

    func testNoCredentialBodyHeaderOrSensitiveURLReachesTheFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let time = FakeClock()
        let log = ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: directory), identity: testIdentity,
            clock: time.clock, scheduler: ManualScheduler(time),
            storage: ProxyHealthFileStorage(directory: directory))
        let secrets = [
            "sk-ant-oat01-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            "https://api.anthropic.com/v1/messages?key=topsecret",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEFghiJKL",
            "hunter2hunter2",
            "/Users/alice/Library/Application Support/Nucleic",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        ]
        log.record(event("listener-reject", stream: "listener", outcome: .failure, detail:
            "bind failed: Authorization: Bearer \(secrets[0]) at \(secrets[1]) token=\(secrets[3]) "
                + "jwt \(secrets[2]) path \(secrets[4]) blob \(secrets[5])"))
        log.record(event("x", stream: "y", container: "evil\nname with spaces/\(secrets[0])"))
        log.flush()
        let raw = try String(contentsOf: directory.appendingPathComponent("proxy-health.jsonl"), encoding: .utf8)
        for secret in secrets {
            XCTAssertFalse(raw.contains(secret), "leaked: \(secret)")
        }
        XCTAssertFalse(raw.contains("topsecret"))
        XCTAssertFalse(raw.contains("alice"))
        XCTAssertTrue(raw.contains("<url>"))
        XCTAssertTrue(raw.contains("<redacted>"))
        XCTAssertTrue(raw.contains("/<home>"))
        XCTAssertEqual(raw.split(separator: "\n").count, 2, "a newline in a field never splits a record")
    }

    func testSanitizeCollapsesWhitespaceAndBoundsUTF8() {
        XCTAssertEqual(ProxyHealthRedaction.sanitize("a\n\tb   c", maxBytes: 50), "a b c")
        XCTAssertEqual(ProxyHealthRedaction.sanitize("x", maxBytes: 0), "")
        XCTAssertEqual(ProxyHealthRedaction.token("Bad Name!", maxBytes: 64), "bad-name-")
        XCTAssertEqual(ProxyHealthRedaction.token("", maxBytes: 64), "unknown")
    }

    // MARK: Bridge lines and routing

    func testBridgeLinesAreParsedStrictlyAndRouted() {
        let line = ProxyHealthBridgeLine.marker
            + #"{"v":1,"event":"probe-failure","outcome":"failure","ts":"2026-10-26T02:25:08.375Z","phase":"http","code":"http-503","duration_ms":6,"num":{"consecutive_failures":1},"first_failure_ts":"2026-10-26T02:25:08.375Z"}"#
        let parsed = ProxyHealthBridgeLine.parse(line, container: "nucleic-control")
        XCTAssertEqual(parsed?.source, .bridgeProbe)
        XCTAssertEqual(parsed?.outcome, .failure)
        XCTAssertEqual(parsed?.phase, "http")
        XCTAssertEqual(parsed?.detail, "code=http-503")
        XCTAssertEqual(parsed?.numbers["consecutive_failures"], 1)
        XCTAssertEqual(parsed?.guestTimestamp, "2026-10-26T02:25:08.375Z")

        let rejected = [
            "nucleic-bridge[proxy]: connection=1 closed reason=idle-timeout",
            ProxyHealthBridgeLine.marker + "{not json",
            ProxyHealthBridgeLine.marker + #"{"v":2,"event":"probe-failure","outcome":"failure"}"#,
            ProxyHealthBridgeLine.marker + #"{"v":1,"event":"delete-everything","outcome":"failure"}"#,
            ProxyHealthBridgeLine.marker + #"{"v":1,"event":"probe-failure","outcome":"failure","phase":"../etc"}"#,
            ProxyHealthBridgeLine.marker + #"{"v":1,"event":"probe-failure","outcome":"failure","code":"Bearer sk-secret"}"#,
            ProxyHealthBridgeLine.marker + #"{"v":1,"event":"probe-failure","outcome":"failure","num":{"x":"text"}}"#,
            ProxyHealthBridgeLine.marker + #"{"v":1,"event":"probe-failure","outcome":"failure","detail":"\#(String(repeating: "a", count: 5000))"}"#,
        ]
        for text in rejected {
            XCTAssertNil(ProxyHealthBridgeLine.parse(text, container: "c"), text.prefix(60).description)
        }

        let rig = makeRig()
        XCTAssertTrue(NucleicLogSink.claudeAuth.diagnosticBridgeLine(line, container: "nucleic-control", to: rig.log))
        XCTAssertFalse(NucleicLogSink.claudeAuth.diagnosticBridgeLine("plain prose", container: "c", to: rig.log))
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.count, 1)
        XCTAssertEqual(rig.storage.records.first?["source"] as? String, "bridge-probe")
        XCTAssertEqual(rig.storage.records.first?["guest_ts"] as? String, "2026-10-26T02:25:08.375Z")
    }

    func testBridgeSummariesDoNotChangeAFailureStreak() {
        let rig = makeRig()
        let summary = ProxyHealthBridgeLine.marker
            + #"{"v":1,"event":"probe-summary","outcome":"info","ts":"2026-10-26T02:30:00.000Z","num":{"ok":9,"failure":0},"first_failure_ts":"2026-10-26T02:00:00.000Z","last_recovery_ts":"2026-10-26T02:10:00.000Z"}"#
        let failure = ProxyHealthBridgeLine.marker
            + #"{"v":1,"event":"probe-failure","outcome":"failure","ts":"2026-10-26T02:31:00.000Z","phase":"connect","code":"connect-refused"}"#
        rig.log.record(ProxyHealthBridgeLine.parse(failure, container: "c")!)
        rig.log.record(ProxyHealthBridgeLine.parse(summary, container: "c")!)
        rig.log.flush()
        let records = rig.storage.records
        XCTAssertEqual(records.map { $0["outcome"] as? String }, ["failure", "info"])
        XCTAssertEqual(records[1]["kind"] as? String, "summary")
        XCTAssertEqual((records[1]["rl"] as? [String: Any])?["first_failure_ts"] as? String, "2026-10-26T02:00:00.000Z")
    }

    func testTheDiagnosticRouteRecordsTypedEventsIntoTheGivenLog() {
        let rig = makeRig()
        NucleicLogSink.claudeAuth.diagnostic(event("listener-open", stream: "listener", outcome: .ok), to: rig.log)
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.first?["event"] as? String, "listener-open")
    }

    // MARK: The health response

    func testTheHealthResponseIsReadStrictly() {
        func response(_ status: String, _ body: String, length: Int? = nil) -> Data {
            Data("HTTP/1.1 \(status)\r\nContent-Length: \(length ?? body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        }
        let good = #"{"service":"claude-token-proxy","version":1,"generation":4}"#
        XCTAssertEqual(ProxyHealthResponse.evaluate(response("200 OK", good), eof: false)?.code, "ok")
        XCTAssertEqual(ProxyHealthResponse.evaluate(response("200 OK", good), eof: false)?.generation, 4)
        XCTAssertEqual(ProxyHealthResponse.evaluate(response("503 Service Unavailable", "x"), eof: false)?.code, "http-503")
        XCTAssertEqual(ProxyHealthResponse.evaluate(response("200 OK", "nope"), eof: false)?.code, "bad-body")
        XCTAssertEqual(
            ProxyHealthResponse.evaluate(
                response("200 OK", #"{"service":"claude-token-proxy","version":1,"generation":4,"token":"x"}"#),
                eof: false)?.code, "bad-body", "an extra member is not a health answer")
        XCTAssertEqual(
            ProxyHealthResponse.evaluate(response("200 OK", #"{"service":"x","version":1,"generation":4}"#), eof: false)?.code,
            "service-mismatch")
        XCTAssertNil(ProxyHealthResponse.evaluate(response("200 OK", good, length: good.utf8.count + 10), eof: false))
        XCTAssertEqual(ProxyHealthResponse.evaluate(response("200 OK", good, length: good.utf8.count + 10), eof: true)?.code, "eof")
        XCTAssertNil(ProxyHealthResponse.evaluate(Data("HTTP/1.1 200".utf8), eof: false))
        XCTAssertEqual(ProxyHealthResponse.evaluate(Data("HTTP/1.1 200".utf8), eof: true)?.code, "eof")
    }

    // MARK: Host probes

    private final class ProbeScript: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [ProxyHealthProbeResult] = []
        private(set) var calls = 0
        private(set) var maxConcurrent = 0
        private var running = 0
        var onRun: (@Sendable () -> Void)?

        func queue(_ result: ProxyHealthProbeResult) { lock.withLock { results.append(result) } }

        func run(_ path: String, _ timeout: TimeInterval) -> ProxyHealthProbeResult {
            lock.withLock {
                calls += 1
                running += 1
                maxConcurrent = max(maxConcurrent, running)
            }
            onRun?()
            return lock.withLock {
                running -= 1
                return results.isEmpty
                    ? ProxyHealthProbeResult(ok: true, code: "ok", phase: "body", durationMillis: 3, generation: 1)
                    : results.removeFirst()
            }
        }
    }

    private func makeProbes(_ rig: Rig, script: ProbeScript, jitter: Double = 0) -> ProxyHealthHostProbes {
        ProxyHealthHostProbes(
            log: rig.log, interval: 15, timeout: 2, jitterFraction: 0.2,
            scheduler: rig.scheduler, jitter: { jitter }, run: script.run)
    }

    func testHostProbesRunOnePerContainerWithoutOverlapAndRecordFailureAndRecovery() {
        let rig = makeRig()
        let script = ProbeScript()
        let probes = makeProbes(rig, script: script)
        probes.start(container: "nucleic-control", socketPath: "/tmp/a.sock", generation: 3)
        probes.start(container: "nucleic-control", socketPath: "/tmp/a.sock", generation: 3)
        XCTAssertEqual(probes.activeContainers, ["nucleic-control"])
        script.queue(ProxyHealthProbeResult(ok: false, code: "connect-refused", phase: "connect", durationMillis: 1))
        script.queue(ProxyHealthProbeResult(ok: false, code: "connect-refused", phase: "connect", durationMillis: 1))
        script.queue(ProxyHealthProbeResult(ok: true, code: "ok", phase: "body", durationMillis: 4, generation: 5))
        script.onRun = { [weak probes] in
            // A timer firing while a probe runs must not start a second one.
            probes?.fire(container: "nucleic-control", token: 1)
            probes?.fire(container: "nucleic-control", token: 2)
        }
        for _ in 0..<3 { rig.scheduler.advance(15) }
        rig.log.flush()

        XCTAssertEqual(script.maxConcurrent, 1, "probes never overlap")
        let records = rig.storage.records.filter { $0["stream"] as? String == "host-probe" }
        XCTAssertEqual(records.map { $0["outcome"] as? String }, ["failure", "failure", "recovered"])
        XCTAssertEqual(records[0]["detail"] as? String, "code=connect-refused")
        XCTAssertEqual(records[0]["phase"] as? String, "connect")
        XCTAssertEqual(records[0]["generation"] as? Int, 3)
        XCTAssertEqual((records[2]["num"] as? [String: Int])?["listener_generation"], 5)
        XCTAssertEqual((records[2]["rl"] as? [String: Any])?["streak"] as? Int, 2)
        XCTAssertEqual(probes.pendingTimers, 1, "one timer per container")
    }

    func testHostProbeIsJitteredAndStopCleansUp() {
        let rig = makeRig()
        let script = ProbeScript()
        for (jitter, expected) in [(-1.0, 12.0), (1.0, 18.0), (0.0, 15.0)] {
            let before = rig.scheduler.delays.count
            let probes = makeProbes(rig, script: script, jitter: jitter)
            probes.start(container: "c", socketPath: "/tmp/a.sock", generation: 1)
            XCTAssertEqual(rig.scheduler.delays[before], expected, accuracy: 0.0001)
            probes.stop(container: "c")
            XCTAssertEqual(probes.activeContainers, [])
        }
        // A timer that was already scheduled does nothing after stop.
        let probes = makeProbes(rig, script: script)
        probes.start(container: "c", socketPath: "/tmp/a.sock", generation: 1)
        probes.stop(container: "c")
        let calls = script.calls
        rig.scheduler.advance(60)
        XCTAssertEqual(script.calls, calls, "a stopped probe never runs")
        XCTAssertEqual(probes.pendingTimers, 0)
    }

    func testAProbeFinishingAfterStopRecordsNothingAndSchedulesNothing() {
        let rig = makeRig()
        let script = ProbeScript()
        let probes = makeProbes(rig, script: script)
        probes.start(container: "c", socketPath: "/tmp/a.sock", generation: 1)
        script.queue(ProxyHealthProbeResult(ok: false, code: "timeout", phase: "response", durationMillis: 2000))
        script.onRun = { [weak probes] in probes?.stop(container: "c") }
        let pendingBefore = rig.scheduler.pending
        rig.scheduler.advance(15)
        rig.log.flush()
        XCTAssertEqual(rig.storage.records.count, 0)
        XCTAssertEqual(rig.scheduler.pending, pendingBefore - 1, "no timer re-armed for a stopped probe")
    }

    func testStoppingAnOlderGenerationLeavesTheNewerProbeRunning() {
        let rig = makeRig()
        let probes = makeProbes(rig, script: ProbeScript())
        probes.start(container: "c", socketPath: "/tmp/new.sock", generation: 5)
        probes.stop(container: "c", generation: 4)
        XCTAssertEqual(probes.activeContainers, ["c"])
        probes.stop(container: "c", generation: 5)
        XCTAssertEqual(probes.activeContainers, [])
    }

    // MARK: The real Unix probe

    #if !os(Windows)
    private func socketPath() -> String { "/tmp/phl-\(UUID().uuidString.prefix(8)).sock" }

    func testTheUnixProbeReadsAGoodAnswerAndNamesEachFailure() throws {
        let good = #"{"service":"claude-token-proxy","version":1,"generation":9}"#
        func canned(_ status: String, _ body: String) -> @Sendable (Int32) -> Void {
            { fd in
                CannedUnixServer.readRequest(fd)
                CannedUnixServer.send(
                    fd, "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            }
        }
        let cases: [(String, @Sendable (Int32) -> Void, String, Bool)] = [
            ("200", canned("200 OK", good), "ok", true),
            ("503", canned("503 Service Unavailable", "Service Unavailable"), "http-503", false),
            ("bad body", canned("200 OK", "oops"), "bad-body", false),
            ("closed", { _ in }, "eof", false),
            ("reset", { fd in CannedUnixServer.readRequest(fd); CannedUnixServer.reset(fd) }, "reset", false),
            ("silent", { fd in CannedUnixServer.readRequest(fd); Thread.sleep(forTimeInterval: 1.5) }, "read-timeout", false),
        ]
        for (name, handler, expected, ok) in cases {
            let path = socketPath()
            let server = try CannedUnixServer(path: path, handler: handler)
            defer { server.stop() }
            let result = ProxyHealthUnixProbe.run(path: path, timeout: name == "silent" ? 0.4 : 2)
            if name == "reset" || name == "closed" {
                XCTAssertTrue(["reset", "eof"].contains(result.code), "\(name): \(result.code)")
            } else {
                XCTAssertEqual(result.code, expected, name)
            }
            XCTAssertEqual(result.ok, ok, name)
            if ok { XCTAssertEqual(result.generation, 9) }
        }
    }

    func testTheUnixProbeDistinguishesAMissingSocketFromARefusingOne() throws {
        let missing = ProxyHealthUnixProbe.run(path: socketPath(), timeout: 1)
        XCTAssertEqual(missing.code, "connect-enoent")
        XCTAssertEqual(missing.phase, "connect")

        // A socket file nobody listens on: bound, then abandoned.
        let path = socketPath()
        let server = try CannedUnixServer(path: path, handler: { _ in })
        server.closeListenerKeepingFile()
        let refused = ProxyHealthUnixProbe.run(path: path, timeout: 1)
        XCTAssertEqual(refused.code, "connect-refused")
        server.stop()

        let tooLong = ProxyHealthUnixProbe.run(path: "/tmp/" + String(repeating: "a", count: 200), timeout: 1)
        XCTAssertEqual(tooLong.code, "path-too-long")
    }
    #endif
}

#if !os(Windows)
/// A one-thread Unix listener that answers each connection with a script.
private final class CannedUnixServer: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var listener: Int32
    private var stopped = false
    private var thread: Thread?

    init(path: String, handler: @escaping @Sendable (Int32) -> Void) throws {
        self.path = path
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
                for (index, byte) in path.utf8CString.enumerated() { dest[index] = byte }
            }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        listener = fd
        let thread = Thread { [weak self] in
            while let self, !self.isStopped {
                var poller = pollfd(fd: self.currentListener, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, 50) > 0 else { continue }
                let client = accept(self.currentListener, nil, nil)
                if client < 0 { continue }
                handler(client)
                close(client)
            }
        }
        self.thread = thread
        thread.start()
    }

    private var isStopped: Bool { lock.withLock { stopped } }
    private var currentListener: Int32 { lock.withLock { listener } }

    /// Stop accepting but leave the socket file behind, so a connect is refused.
    func closeListenerKeepingFile() {
        lock.withLock {
            stopped = true
            if listener >= 0 { close(listener) }
            listener = -1
        }
        Thread.sleep(forTimeInterval: 0.2)
    }

    func stop() {
        lock.withLock {
            stopped = true
            if listener >= 0 { close(listener) }
            listener = -1
        }
        unlink(path)
    }

    static func readRequest(_ fd: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while !String(decoding: data, as: UTF8.self).contains("\r\n\r\n") {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { return }
            data.append(buffer, count: count)
        }
    }

    static func send(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Close with a zero linger so the peer sees a reset, not an end of file.
    static func reset(_ fd: Int32) {
        var linger = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
    }
}
#endif
