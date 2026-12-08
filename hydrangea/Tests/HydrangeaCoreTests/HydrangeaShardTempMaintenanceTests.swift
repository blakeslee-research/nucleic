import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Incident S4 / O2: the stale-temp sweep removes only what is provably nobody's work in
/// progress. Each test builds a store root by hand — temps, owner records, symlinks — so every
/// ownership class and every refusal is exercised without racing a real writer.
@Suite("Hydrangea shard temp maintenance")
struct HydrangeaShardTempMaintenanceTests {
    private let project = UUID(uuidString: "5A1E0000-0000-4000-8000-00000000AAAA")!
    private let otherProject = UUID(uuidString: "5A1E0000-0000-4000-8000-00000000BBBB")!
    private let twoHours: TimeInterval = 7200

    private final class Box: @unchecked Sendable {
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-o2-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private func projectDir(_ box: Box, _ uuid: UUID? = nil) -> URL {
        box.root.appendingPathComponent((uuid ?? project).uuidString, isDirectory: true)
    }

    private func newName() -> String { ".tmp-\(UUID().uuidString)" }

    /// A regular temp `age` seconds old, `size` bytes. Returns its URL.
    @discardableResult
    private func makeTemp(
        in dir: URL, name: String? = nil, age: TimeInterval, size: Int = 1024
    ) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name ?? newName())
        try Data(repeating: 0x7, count: size).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    private func ownersDir(_ box: Box) -> URL {
        box.root.appendingPathComponent(".shard-maintenance/owners", isDirectory: true)
    }

    private func writeOwner(
        _ box: Box, for temp: URL, pid: Int32, start: String, directory: String = ""
    ) throws {
        try FileManager.default.createDirectory(
            at: ownersDir(box), withIntermediateDirectories: true)
        let name = temp.lastPathComponent
        let record = HydrangeaShardTempOwner(
            v: HydrangeaShardTempOwner.currentVersion, temp: name, directory: directory,
            pid: pid, processStart: start, instance: UUID().uuidString, createdAtMs: 1)
        let uuid = String(name.dropFirst(5))
        try JSONEncoder().encode(record).write(
            to: ownersDir(box).appendingPathComponent("\(uuid).json"))
    }

    private func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private func store(_ box: Box) -> HydrangeaShardStore {
        HydrangeaShardStore(root: box.root, keyProvider: { _ in nil })
    }

    // MARK: - Ownership classes

    @Test func oldTempWithLiveOwnerIsRetainedHoweverOld() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: 30 * 24 * 3600)
        let me = try #require(HydrangeaProcessIdentity.current)
        try writeOwner(box, for: temp, pid: getpid(), start: me)

        let report = await store(box).sweepStaleTemps()

        #expect(exists(temp))
        #expect(report.removedCount == 0)
        #expect(report.retainedCounts[.ownerAlive] == 1)
        #expect(report.tempsFound == 1)
    }

    // MARK: - Legacy (no owner record)

    // MARK: - Containment

    @Test func symlinkedProjectDirectoryIsNeverEntered() async throws {
        let box = try Box()
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-o2-outside-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let escaped = try makeTemp(in: outside, age: twoHours)
        let escapedFanOut = try makeTemp(
            in: outside.appendingPathComponent("objects/ab", isDirectory: true), age: twoHours)
        try FileManager.default.createSymbolicLink(
            at: projectDir(box), withDestinationURL: outside)

        let report = await store(box).sweepStaleTemps()

        #expect(exists(escaped) && exists(escapedFanOut))
        #expect(report.removedCount == 0)
        #expect(report.tempsFound == 0)
        #expect(report.skippedDirectories == [project.uuidString])
    }

    @Test func symlinkedFanOutDirectoryAndSymlinkTempsAreNeverFollowed() async throws {
        let box = try Box()
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-o2-outside-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let escaped = try makeTemp(in: outside, age: twoHours)
        let dir = projectDir(box)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("objects", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("objects/cd"), withDestinationURL: outside)

        // A recognised temp name that is itself a symlink to canonical metadata.
        let heads = dir.appendingPathComponent("heads.json")
        try Data("{}".utf8).write(to: heads)
        let link = dir.appendingPathComponent(newName())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: heads)
        // …and one that is a directory.
        let directory = dir.appendingPathComponent(newName(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let report = await store(box).sweepStaleTemps()

        #expect(exists(escaped))
        #expect(FileManager.default.fileExists(atPath: heads.path))
        #expect(exists(link) && exists(directory))
        #expect(report.removedCount == 0)
        #expect(report.skippedDirectories.contains("\(project.uuidString)/objects/cd"))
    }

    @Test func onlyKnownDirectoriesAndCanonicalTempNamesAreSwept() async throws {
        let box = try Box()
        let dir = projectDir(box)
        let swept = [
            try makeTemp(in: box.root, age: twoHours),  // eviction-history.json's directory
            try makeTemp(in: dir, age: twoHours),
            try makeTemp(in: dir.appendingPathComponent("objects/ab", isDirectory: true), age: twoHours),
            try makeTemp(in: dir.appendingPathComponent("manifests/0f", isDirectory: true), age: twoHours),
            try makeTemp(in: projectDir(box, otherProject), age: twoHours),
        ]
        let kept = [
            // quarantine is never touched
            try makeTemp(in: dir.appendingPathComponent("objects/quarantine", isDirectory: true), age: twoHours),
            try makeTemp(in: dir.appendingPathComponent("manifests/quarantine", isDirectory: true), age: twoHours),
            // unknown directories
            try makeTemp(in: dir.appendingPathComponent("scratch", isDirectory: true), age: twoHours),
            try makeTemp(in: dir.appendingPathComponent("objects/abc", isDirectory: true), age: twoHours),
            try makeTemp(in: dir.appendingPathComponent("objects/ab/deeper", isDirectory: true), age: twoHours),
            try makeTemp(in: box.root.appendingPathComponent("not-a-project", isDirectory: true), age: twoHours),
            // lookalike names
            try makeTemp(in: dir, name: ".tmp-not-a-uuid", age: twoHours),
            try makeTemp(in: dir, name: ".tmp-\(UUID().uuidString.lowercased())", age: twoHours),
            try makeTemp(in: dir, name: ".hidden", age: twoHours),
            try makeTemp(in: dir, name: "heads.json", age: twoHours),
            try makeTemp(in: dir, name: "retention-roots.json", age: twoHours),
            try makeTemp(in: dir, name: "tmp-\(UUID().uuidString)", age: twoHours),
        ]

        let report = await store(box).sweepStaleTemps()

        #expect(swept.allSatisfy { !exists($0) })
        #expect(kept.allSatisfy { exists($0) })
        #expect(report.removedCount == swept.count)
        #expect(Set(report.projectsAffected) == [project, otherProject])
    }

    @Test func hardLinkedTempIsRetained() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        let alias = projectDir(box).appendingPathComponent("heads.json")
        try FileManager.default.linkItem(at: temp, to: alias)

        let report = await store(box).sweepStaleTemps()

        #expect(exists(temp) && exists(alias))
        #expect(report.retainedCounts[.multiplyLinked] == 1)
    }

    // MARK: - Revalidation, failure, interruption

    @Test func inodeReplacedBetweenDecisionAndUnlinkIsRetained() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours, size: 100)
        let replacement = Data(repeating: 0x9, count: 300)
        let hooks = HydrangeaShardTempMaintenance.Hooks(beforeRevalidate: { path in
            // A different file takes the name — as a fresh writer's temp could.
            try? FileManager.default.removeItem(atPath: path)
            _ = FileManager.default.createFile(atPath: path, contents: replacement)
        })

        let report = await store(box).sweepStaleTemps(
            policy: HydrangeaShardTempSweepPolicy(), hooks: hooks)

        #expect(try Data(contentsOf: temp) == replacement)
        #expect(report.removedCount == 0)
        #expect(report.retainedCounts[.changedUnderneath] == 1)
    }

    // MARK: - Owner records

    // MARK: - Writer protocol

    // MARK: - Accounting

    // MARK: - Helpers

}
