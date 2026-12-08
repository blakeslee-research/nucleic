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

    // MARK: Durability classes

    // MARK: Rate limits and summaries

    // MARK: Bounds

    // MARK: Failing writers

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
}
