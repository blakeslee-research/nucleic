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

    private func ownerFile(_ box: Box, for temp: URL) -> URL {
        ownersDir(box).appendingPathComponent("\(temp.lastPathComponent.dropFirst(5)).json")
    }

    private func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private func store(_ box: Box) -> HydrangeaShardStore {
        HydrangeaShardStore(root: box.root, keyProvider: { _ in nil })
    }

    /// A short-lived child, reaped: its PID is provably gone (and may be reused by the kernel).
    private func deadChild() throws -> (pid: Int32, start: String) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        let start = HydrangeaProcessIdentity.startIdentity(pid: pid) ?? "unreadable"
        kill(pid, SIGKILL)  // SIGTERM can be ignored by a sandbox-inherited disposition
        child.waitUntilExit()
        return (pid, start)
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

    @Test func pausedOwnerProcessIsNotMistakenForDead() async throws {
        let box = try Box()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() }
        kill(child.processIdentifier, SIGSTOP)  // a stopped (paused) writer is still the owner
        let start = try #require(HydrangeaProcessIdentity.startIdentity(pid: child.processIdentifier))
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        try writeOwner(box, for: temp, pid: child.processIdentifier, start: start)

        let report = await store(box).sweepStaleTemps()
        #expect(exists(temp))
        #expect(report.retainedCounts[.ownerAlive] == 1)

        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let after = await store(box).sweepStaleTemps()
        #expect(!exists(temp))
        #expect(after.removed.first?.basis == .recordedOwnerGone)
    }

    @Test func recycledPIDWithDifferentStartIdentityIsGone() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours, size: 4096)
        // Our own PID is certainly alive — but the record names another process's start.
        try writeOwner(box, for: temp, pid: getpid(), start: "forgotten-process-start")

        let report = await store(box).sweepStaleTemps()

        #expect(!exists(temp))
        #expect(!exists(ownerFile(box, for: temp)))
        #expect(report.removed.map(\.basis) == [.recordedOwnerGone])
        #expect(report.bytesReclaimed == 4096)
        #expect(report.projectsAffected == [project])
    }

    @Test func exitedOwnerIsGoneAndRecordIsDropped() async throws {
        let box = try Box()
        let dead = try deadChild()
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        try writeOwner(box, for: temp, pid: dead.pid, start: dead.start)

        let report = await store(box).sweepStaleTemps()

        #expect(!exists(temp))
        #expect(!exists(ownerFile(box, for: temp)))
        #expect(report.removedCount == 1)
    }

    @Test func ownerNamingTheCurrentProcessIsNeverRemoved() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        // Alive where the start identity is readable; `.unknown` (still retained) where it is not.
        let me = HydrangeaProcessIdentity.current
        try writeOwner(box, for: temp, pid: getpid(), start: me ?? "unreadable")
        let report = await store(box).sweepStaleTemps()
        #expect(exists(temp))
        #expect(report.retainedCounts[.ownerAlive, default: 0] + report.retainedCounts[.ownerUnknown, default: 0] == 1)
    }

    @Test func freshTempIsRetainedEvenWhenOwnerIsGone() async throws {
        let box = try Box()
        let dead = try deadChild()
        let recorded = try makeTemp(in: projectDir(box), age: 5)
        try writeOwner(box, for: recorded, pid: dead.pid, start: dead.start)
        let legacy = try makeTemp(in: projectDir(box), age: 5)

        let report = await store(box).sweepStaleTemps()

        #expect(exists(recorded) && exists(legacy))
        #expect(report.retainedCounts[.fresh] == 2)
        #expect(report.removedCount == 0)
    }

    // MARK: - Legacy (no owner record)

    @Test func legacyTempIsSweptUnderTheExclusiveLock() async throws {
        let box = try Box()
        let legacy = try makeTemp(in: projectDir(box), age: twoHours, size: 2048)

        let report = await store(box).sweepStaleTemps()

        #expect(!exists(legacy))
        #expect(report.removed.map(\.basis) == [.legacyExclusive])
        #expect(report.bytesReclaimed == 2048)
    }

    @Test func legacyTempIsRetainedWhileAWriterHoldsTheSharedLock() async throws {
        let box = try Box()
        let legacy = try makeTemp(in: projectDir(box), age: twoHours)
        // A sidecar-aware writer mid-write: it holds LOCK_SH for the write's duration.
        let scope = HydrangeaShardTempWriteScope(root: box.root)
        defer { scope.finish() }

        let report = await store(box).sweepStaleTemps()

        #expect(exists(legacy))
        #expect(report.retainedCounts[.legacyNotQuiescent] == 1)

        scope.finish()  // the writer is done: the lock is released
        let after = await store(box).sweepStaleTemps()
        #expect(!exists(legacy))
        #expect(after.removedCount == 1)
    }

    @Test func legacyTempIsRetainedWhenLegacySweepIsDisabled() async throws {
        let box = try Box()
        let legacy = try makeTemp(in: projectDir(box), age: twoHours)
        var policy = HydrangeaShardTempSweepPolicy()
        policy.sweepLegacy = false

        let report = await store(box).sweepStaleTemps(policy: policy)

        #expect(exists(legacy))
        #expect(report.retainedCounts[.legacyDisabled] == 1)
    }

    @Test func unparseableOwnerRecordIsTreatedAsLegacy() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        try FileManager.default.createDirectory(at: ownersDir(box), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: ownerFile(box, for: temp))
        let scope = HydrangeaShardTempWriteScope(root: box.root)  // blocks the exclusive lock
        defer { scope.finish() }

        let report = await store(box).sweepStaleTemps()

        #expect(exists(temp))
        #expect(report.retainedCounts[.legacyNotQuiescent] == 1)
    }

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

    @Test func ownerRecordChangedBetweenDecisionAndUnlinkIsRetained() async throws {
        let box = try Box()
        let temp = try makeTemp(in: projectDir(box), age: twoHours)
        try writeOwner(box, for: temp, pid: getpid(), start: "forgotten-process-start")
        let me = try #require(HydrangeaProcessIdentity.current)
        let hooks = HydrangeaShardTempMaintenance.Hooks(beforeRevalidate: { _ in
            // A live writer adopts the temp after the decision.
            let record = HydrangeaShardTempOwner(
                v: 1, temp: temp.lastPathComponent, directory: "", pid: getpid(),
                processStart: me, instance: "adopter", createdAtMs: 2)
            try? JSONEncoder().encode(record).write(to: ownerFile(box, for: temp))
        })

        let report = await store(box).sweepStaleTemps(
            policy: HydrangeaShardTempSweepPolicy(), hooks: hooks)

        #expect(exists(temp))
        #expect(report.retainedCounts[.changedUnderneath] == 1)
    }

    @Test func permissionFailureRetainsAndTheSweepContinues() async throws {
        let box = try Box()
        let denied = try makeTemp(in: projectDir(box), name: ".tmp-00000000-0000-4000-8000-000000000001", age: twoHours)
        let allowed = try makeTemp(in: projectDir(box), name: ".tmp-00000000-0000-4000-8000-000000000002", age: twoHours)
        let hooks = HydrangeaShardTempMaintenance.Hooks(unlinkTemp: { fd, name in
            if name.hasSuffix("0001") { return EACCES }
            return unlinkat(fd, name, 0) == 0 ? 0 : errno
        })

        let report = await store(box).sweepStaleTemps(
            policy: HydrangeaShardTempSweepPolicy(), hooks: hooks)

        #expect(exists(denied))
        #expect(!exists(allowed))
        #expect(report.removedCount == 1)
        #expect(report.retainedCounts[.removalFailed] == 1)
        #expect(report.retained.first?.errnoValue == EACCES)
        #expect(report.bytesReclaimed == 1024)
    }

    @Test func interruptedSweepResumesAndIsIdempotent() async throws {
        let box = try Box()
        let temps = try (0..<5).map { _ in try makeTemp(in: projectDir(box), age: twoHours) }
        var policy = HydrangeaShardTempSweepPolicy()
        policy.maxRemovals = 2
        let sweeper = store(box)

        let first = await sweeper.sweepStaleTemps(policy: policy)
        #expect(first.truncated)
        #expect(first.removedCount == 2)
        #expect(temps.filter(exists).count == 3)

        let second = await sweeper.sweepStaleTemps(policy: policy)
        #expect(second.truncated)
        #expect(second.removedCount == 2)

        let third = await sweeper.sweepStaleTemps(policy: policy)
        #expect(!third.truncated)
        #expect(third.removedCount == 1)
        #expect(temps.allSatisfy { !exists($0) })

        let fourth = await sweeper.sweepStaleTemps(policy: policy)
        #expect(fourth.removedCount == 0 && fourth.tempsFound == 0 && !fourth.truncated)
    }

    @Test func entryAndTimeBoundsTruncateWithoutRemovingPastTheBound() async throws {
        let box = try Box()
        let temps = try (0..<4).map { _ in try makeTemp(in: projectDir(box), age: twoHours) }
        var policy = HydrangeaShardTempSweepPolicy()
        policy.timeBudget = 0

        let timed = await store(box).sweepStaleTemps(policy: policy)
        #expect(timed.truncated && timed.stopReason == "time budget exhausted")
        #expect(timed.removedCount == 0)

        policy = HydrangeaShardTempSweepPolicy(maxEntriesExamined: 2)
        let bounded = await store(box).sweepStaleTemps(policy: policy)
        #expect(bounded.truncated)
        #expect(bounded.entriesExamined <= 3)
        #expect(temps.filter(exists).count == 4 - bounded.removedCount)
    }

    @Test func missingRootIsAnEmptyReport() async throws {
        let box = try Box()
        let absent = HydrangeaShardStore(
            root: box.root.appendingPathComponent("never-created"), keyProvider: { _ in nil })
        let report = await absent.sweepStaleTemps()
        #expect(report.removedCount == 0 && report.tempsFound == 0 && report.stopReason == nil)
    }

    // MARK: - Owner records

    @Test func orphanOwnerRecordsAreReconciledByOwnerLiveness() async throws {
        let box = try Box()
        let dead = try deadChild()
        let me = try #require(HydrangeaProcessIdentity.current)
        let goneTemp = projectDir(box).appendingPathComponent(newName())
        let liveTemp = projectDir(box).appendingPathComponent(newName())
        try FileManager.default.createDirectory(at: projectDir(box), withIntermediateDirectories: true)
        try writeOwner(box, for: goneTemp, pid: dead.pid, start: dead.start)  // temp already gone
        try writeOwner(box, for: liveTemp, pid: getpid(), start: me)  // a write about to create it

        let report = await store(box).sweepStaleTemps()

        #expect(!exists(ownerFile(box, for: goneTemp)))
        #expect(exists(ownerFile(box, for: liveTemp)))
        #expect(report.orphanOwnerRecordsRemoved == 1)
    }

    // MARK: - Writer protocol

    @Test func scopeRecordsOwnerForTheTempAndDropsItWhenTheWriteReturns() throws {
        let box = try Box()
        let target = projectDir(box).appendingPathComponent("heads.json")
        let seen = LockedPaths()
        let scope = HydrangeaShardTempWriteScope(root: box.root, kind: .metadata)
        var io = scope.instrumented(.system)
        let rename = io.rename
        io.rename = { from, to in
            // Mid-write: the owner record exists, names this process, and matches the temp.
            let name = URL(fileURLWithPath: from).lastPathComponent
            let record = ownersDir(box).appendingPathComponent("\(name.dropFirst(5)).json")
            if let data = try? Data(contentsOf: record),
               let owner = try? JSONDecoder().decode(HydrangeaShardTempOwner.self, from: data),
               owner.temp == name, owner.pid == getpid(),
               owner.processStart == HydrangeaProcessIdentity.current,
               owner.directory == project.uuidString
            {
                seen.add(name)
            }
            return rename(from, to)
        }

        try HydrangeaDurableFileWriter.write(Data("heads".utf8), to: target, io: io)
        scope.finish()

        #expect(seen.paths.count == 1)
        #expect(try Data(contentsOf: target) == Data("heads".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: ownersDir(box).path)
        #expect(leftovers.isEmpty)
    }

    @Test func storeWritesLeaveNoTempsAndNoOwnerRecords() async throws {
        let box = try Box()
        let sealer = store(box)
        // Any store write goes through the instrumented path; a manifest blob is the simplest
        // public one that needs no key.
        let blob = Data("manifest ciphertext".utf8)
        try await sealer.putManifest(
            ciphertext: blob, expectedID: HydrangeaCrypto.blobID(blob), projectUUID: project)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: ownersDir(box).path)) ?? []
        #expect(leftovers.isEmpty)
        let report = await sweeperReport(sealer)
        #expect(report.tempsFound == 0)
        // The sidecar is hidden bookkeeping, never a project.
        #expect(await sealer.knownProjects() == [project])
    }

    @Test func failedWriteDropsItsOwnerRecordAndLeavesNoTemp() throws {
        let box = try Box()
        let target = projectDir(box).appendingPathComponent("heads.json")
        let scope = HydrangeaShardTempWriteScope(root: box.root, kind: .metadata)
        var io = scope.instrumented(.system)
        io.rename = { _, _ in .fail(EXDEV) }

        #expect(throws: HydrangeaDurableFileWriter.Failure.self) {
            try HydrangeaDurableFileWriter.write(Data("x".utf8), to: target, io: io)
        }
        scope.finish()

        let names = try FileManager.default.contentsOfDirectory(atPath: projectDir(box).path)
        #expect(names.filter { $0.hasPrefix(".tmp-") }.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ownersDir(box).path).isEmpty)
    }

    @Test func blobWriteLeavesNoOwnerRecordButStillHoldsTheSharedLock() async throws {
        let box = try Box()
        let target = projectDir(box).appendingPathComponent("objects/ab/\(UUID().uuidString)")
        let recordsMidWrite = LockedPaths()
        let legacyTemp = try makeTemp(in: projectDir(box), age: twoHours)
        let sweepReports = LockedPaths()
        let scope = HydrangeaShardTempWriteScope(root: box.root, kind: .blob)
        var io = scope.instrumented(.system)
        let rename = io.rename
        io.rename = { from, to in
            // Mid-write: no owner record for the blob's temp (or for anything else).
            let owners = (try? FileManager.default.contentsOfDirectory(atPath: ownersDir(box).path)) ?? []
            for name in owners { recordsMidWrite.add(name) }
            sweepReports.add("rename")
            return rename(from, to)
        }

        try HydrangeaDurableFileWriter.write(Data("blob".utf8), to: target, io: io)

        #expect(sweepReports.paths == ["rename"])  // the hook ran: the assertion below is not vacuous
        #expect(recordsMidWrite.paths.isEmpty)
        // The writer is still in scope: its LOCK_SH keeps the exclusive legacy sweep out.
        let during = await store(box).sweepStaleTemps()
        #expect(exists(legacyTemp))
        #expect(during.retainedCounts[.legacyNotQuiescent] == 1)

        scope.finish()
        // A blob scope never even opens `owners/`.
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: ownersDir(box).path)) ?? []).isEmpty)
        let after = await store(box).sweepStaleTemps()
        #expect(!exists(legacyTemp))
        #expect(after.removedCount == 1)
    }

    // MARK: - Accounting

    @Test func sweepRefreshesTheProjectsUsageFigure() async throws {
        let box = try Box()
        let dir = projectDir(box)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 500).write(to: dir.appendingPathComponent("heads.json"))
        try makeTemp(in: dir, age: twoHours, size: 7000)
        let sweeper = store(box)
        let before = try await sweeper.strictTotalUsage()
        #expect(before.bytesTotal == 7500)

        let report = await sweeper.sweepStaleTemps()

        #expect(report.bytesReclaimed == 7000)
        #expect(try await sweeper.strictTotalUsage().bytesTotal == 500)
    }

    // MARK: - Helpers

    private final class LockedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func add(_ path: String) { lock.lock(); storage.append(path); lock.unlock() }
        var paths: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    }

    private func sweeperReport(_ store: HydrangeaShardStore) async -> HydrangeaShardTempSweepReport {
        await store.sweepStaleTemps(policy: HydrangeaShardTempSweepPolicy(minimumAge: 0))
    }
}
