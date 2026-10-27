import Foundation
import Testing

@testable import HydrangeaConvergence

/// D14: the parked set survives an owner restart (`parked.json`), and a restart judges each record
/// against the checkout before the lane is seeded from it.
@Suite("Implicit path locks persistence", .serialized)
struct ImplicitPathLocksPersistenceTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        func now() -> Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    actor Authority: ImplicitLockPort {
        var blocked: Set<String> = []
        func setBlocked(_ paths: Set<String>) { blocked = paths }

        func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
            var out: [String: ImplicitLockOutcome] = [:]
            for path in paths { out[path] = blocked.contains(path) ? .denied : .granted }
            return out
        }
        func release(paths: [String]) async {}
        func holder(of path: String) async -> String? { "Studio" }
    }

    /// The checkout, as `localVersion` reads it.
    final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [String: ParkedLocalVersion] = [:]
        func set(_ path: String, _ version: ParkedLocalVersion) { lock.withLock { versions[path] = version } }
        func read(_ path: String) -> ParkedLocalVersion {
            lock.withLock { versions[path] ?? .absent }
        }
    }

    private static let laneEntry = LaneEntry(
        kind: .file, size: 5, digest: "lane-digest", chunks: ["chunk-1"])

    private func directory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("parked-\(UUID().uuidString)", isDirectory: true)
    }

    private func make(
        _ authority: Authority, _ clock: Clock, store: ParkedEditStore, disk: Disk = Disk(),
        aside: @escaping @Sendable (Set<String>) async -> [String: ParkedAside] = { paths in
            Dictionary(uniqueKeysWithValues: paths.map {
                ($0, ParkedAside(location: "stamp/\($0)", localDigest: "edit-digest"))
            })
        }
    ) -> ImplicitPathLocks {
        ImplicitPathLocks(
            port: authority, now: { clock.now() }, aside: aside,
            localVersion: { disk.read($0) }, store: store)
    }

    @Test("a parked set round-trips: lane entry, local digest, aside, holder and age")
    func roundTrip() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ParkedEditStore(directory: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt", "new.txt"])
        let clock = Clock()
        let first = make(authority, clock, store: store)
        let entry = Self.laneEntry
        let result = await first.authorize(
            ["a.txt", "new.txt"], laneEntries: { _ in ["a.txt": entry] })
        #expect(result.parked == ["a.txt", "new.txt"])

        // The file is on disk the moment the park returns, before any restart.
        let onDisk = store.load()
        #expect(onDisk.problem == nil)
        let byPath = Dictionary(uniqueKeysWithValues: onDisk.records.map { ($0.path, $0) })
        #expect(Set(byPath.keys) == ["a.txt", "new.txt"])
        #expect(byPath["a.txt"]?.laneEntry == entry)
        #expect(byPath["new.txt"]?.laneEntry == nil, "a file only the edit created has no lane entry")
        #expect(byPath["a.txt"]?.localDigest == "edit-digest")
        #expect(byPath["a.txt"]?.aside == "stamp/a.txt")
        #expect(byPath["a.txt"]?.holder == "Studio")
        #expect(byPath["a.txt"]?.since == clock.now())

        // A new process: the edits are still on disk and not the lane's.
        let disk = Disk()
        disk.set("a.txt", .present(digest: "edit-digest", executable: false, symlink: false))
        disk.set("new.txt", .present(digest: "created", executable: false, symlink: false))
        clock.advance(300)
        let second = make(authority, clock, store: store, disk: disk)
        let restored = await second.restoredParked()
        #expect(Set(restored.keys) == ["a.txt", "new.txt"])
        #expect(restored["a.txt"] == .some(entry))
        #expect(restored["new.txt"] == .some(nil), "present with a nil entry: left out of the seed")
        #expect(await second.isParked("a.txt"))
        #expect(await second.parkedPaths() == ["a.txt", "new.txt"])
        let listed = await second.parkedEdits()
        #expect(listed.map(\.path) == ["a.txt", "new.txt"])
        #expect(listed.first?.since == Date(timeIntervalSince1970: 1_800_000_000), "the age is kept")
        #expect(listed.first?.aside == "stamp/a.txt")
        // And a second call answers from memory, the same set.
        #expect(await second.restoredParked().keys.sorted() == ["a.txt", "new.txt"])
    }

    @Test("a restored parked path is asked for again, and a grant removes its record")
    func grantAfterRestoreClearsTheRecord() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ParkedEditStore(directory: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let clock = Clock()
        let first = make(authority, clock, store: store)
        _ = await first.authorize(["a.txt"], laneEntries: { _ in ["a.txt": Self.laneEntry] })

        let disk = Disk()
        disk.set("a.txt", .present(digest: "edit-digest", executable: false, symlink: false))
        let second = make(authority, clock, store: store, disk: disk)
        _ = await second.restoredParked()
        clock.advance(5)
        #expect(await second.tick(fence: 0, fenceApplied: { _ in true }).isEmpty)
        #expect(store.load().records.map(\.path) == ["a.txt"])

        await authority.setBlocked([])
        clock.advance(5)
        #expect(await second.tick(fence: 0, fenceApplied: { _ in true }) == ["a.txt"])
        #expect(store.load().records.isEmpty, "granted: the edit streams, nothing waits any more")
        #expect(await second.parkedPaths().isEmpty)
    }

    @Test("a discard removes the record")
    func discardClearsTheRecord() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ParkedEditStore(directory: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt", "b.txt"])
        let locks = make(authority, Clock(), store: store)
        _ = await locks.authorize(["a.txt", "b.txt"])
        #expect(Set(store.load().records.map(\.path)) == ["a.txt", "b.txt"])
        #expect(await locks.discard("a.txt"))
        #expect(store.load().records.map(\.path) == ["b.txt"])
    }

    @Test("a revert detected at restore un-parks the path and leaves it to the seed")
    func revertAtRestoreUnparks() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ParkedEditStore(directory: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt", "made.txt", "chmod.sh", "other.txt"])
        let clock = Clock()
        let first = make(authority, clock, store: store)
        let entry = Self.laneEntry
        let script = LaneEntry(kind: .file, executable: false, size: 3, digest: "script")
        _ = await first.authorize(
            ["a.txt", "made.txt", "chmod.sh", "other.txt"],
            laneEntries: { _ in ["a.txt": entry, "chmod.sh": script, "other.txt": entry] })

        let disk = Disk()
        // Back to the lane's version.
        disk.set("a.txt", .present(digest: entry.digest, executable: false, symlink: false))
        // The file only the edit made is gone again.
        disk.set("made.txt", .absent)
        // Same bytes but executable now: still an edit.
        disk.set("chmod.sh", .present(digest: "script", executable: true, symlink: false))
        // Cannot tell: stays parked.
        disk.set("other.txt", .unreadable)
        let second = make(authority, clock, store: store, disk: disk)
        let restored = await second.restoredParked()
        #expect(Set(restored.keys) == ["chmod.sh", "other.txt"])
        #expect(await second.restoredReverted == ["a.txt", "made.txt"])
        #expect(await second.parkedPaths() == ["chmod.sh", "other.txt"])
        #expect(Set(store.load().records.map(\.path)) == ["chmod.sh", "other.txt"],
            "the un-parked records are gone from the file")
    }

    @Test("an aside that fails still parks, and the failure is surfaced and kept")
    func asideFailedIsSurfaced() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ParkedEditStore(directory: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt", "ok.txt"])
        let clock = Clock()
        let locks = make(authority, clock, store: store, aside: { paths in
            var out: [String: ParkedAside] = [:]
            for path in paths {
                out[path] = path == "a.txt"
                    ? ParkedAside(failure: "backup could not be written (No space left on device, errno 28)")
                    : ParkedAside(location: "stamp/\(path)", localDigest: "d")
            }
            return out
        })
        let result = await locks.authorize(["a.txt", "ok.txt"])
        #expect(result.parked == ["a.txt", "ok.txt"], "withholding destroys nothing: it still parks")
        let listed = Dictionary(uniqueKeysWithValues: await locks.parkedEdits().map { ($0.path, $0) })
        #expect(listed["a.txt"]?.asideFailed?.contains("errno 28") == true)
        #expect(listed["a.txt"]?.aside == nil)
        #expect(listed["ok.txt"]?.asideFailed == nil && listed["ok.txt"]?.aside == "stamp/ok.txt")

        // The failure is on the record, so a restart still shows it.
        let disk = Disk()
        disk.set("a.txt", .present(digest: "x", executable: false, symlink: false))
        disk.set("ok.txt", .present(digest: "y", executable: false, symlink: false))
        let second = make(authority, clock, store: store, disk: disk)
        _ = await second.restoredParked()
        let again = Dictionary(uniqueKeysWithValues: await second.parkedEdits().map { ($0.path, $0) })
        #expect(again["a.txt"]?.asideFailed?.contains("errno 28") == true)
    }

    @Test("an unreadable parked.json is kept aside and reported, never trusted or deleted")
    func corruptStoreIsKeptAside() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ParkedEditStore(directory: dir)
        try Data("{ not json".utf8).write(to: store.url)
        let locks = make(Authority(), Clock(), store: store)
        #expect(await locks.restoredParked().isEmpty)
        let problem = try #require(await locks.restoreProblem)
        #expect(problem.contains("parked.json unreadable"))
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("parked.json.unreadable-") }
        #expect(kept.count == 1)
    }

    @Test("without a store nothing is written and nothing is restored")
    func noStore() async {
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let locks = ImplicitPathLocks(port: authority, now: { Date() })
        _ = await locks.authorize(["a.txt"])
        #expect(await locks.restoredParked().keys.sorted() == ["a.txt"])
        #expect(await locks.storeFailures == 0)
    }

    @Test("a store that cannot be written is counted and the set in memory still withholds")
    func unwritableStoreIsCounted() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A file where the store's directory should be.
        try Data().write(to: dir)
        let authority = Authority()
        await authority.setBlocked(["a.txt"])
        let locks = make(authority, Clock(), store: ParkedEditStore(directory: dir))
        let result = await locks.authorize(["a.txt"])
        #expect(result.parked == ["a.txt"])
        #expect(await locks.storeFailures > 0)
    }
}
