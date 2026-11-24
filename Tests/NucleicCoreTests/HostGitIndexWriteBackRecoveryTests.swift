// Round 6d of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.14), delta review 7's F3: the checked index copy's
// write-back survives interruption. Every call keeps a record under the data root (`<dataRoot>/host-git/index-journal`);
// a kill leaves the record, the app's `index.lock` and the copy, which launch recovery (`HostGitIndexWriteBack`) or the
// next call on the same index settles; a body that throws after the repository moved still writes git's copy back when
// the index is the one copied. Real git in throwaway repositories under a fresh temporary folder, run through `Process`
// in the wrapper's body and probe (no user or system config); every test has its own data root, trust snapshot and log
// capture. A kill is simulated with the DEBUG seam `HostGitStaging.testKill`, which leaves exactly what a killed app
// leaves (its descriptors closed, which drops the record's `.live` lock as the kernel would).
#if DEBUG && !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Host git: interrupted write-backs of the checked index copy (round 6d, F3)")
struct HostGitIndexWriteBackRecoveryTests {
    /// F3 (a): the app is killed between taking `index.lock` and the rename. The lock stays, and the user's own git cannot
    /// write the index. At launch the lock, provably the app's own, is removed, the index is as it was, M32's rolled-back
    /// line is posted, and plain `git add` works again. Before this round nothing removed the lock.
    @Test func staleLockOfAKilledCallIsRemovedAtLaunch() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let before = try f.indexBytes()
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            try await f.wrap(kill: .beforeBody) { _ in Issue.record("the body ran after the kill point") }
        }
        #expect(f.exists(f.lockPath))
        #expect(f.records().count == 1)
        let blocked = try f.git(["add", "new.txt"], allowFailure: true)
        #expect(blocked.status != 0 && blocked.errors.contains("index.lock"), "\(blocked.errors)")

        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(!f.exists(f.lockPath))
        #expect(try f.indexBytes() == before)
        #expect(f.records().isEmpty)
        #expect(f.copies().isEmpty)
        #expect(capture.notices.contains {
            $0.kind == .indexRecovered && $0.detail == "rolled-back" && $0.commonDirectory == f.commonDirectory
        })
        #expect(capture.lines.contains { $0.line == "hostgit.index.recovered repo=\(f.hash) site=launch outcome=released" })
        try f.git(["add", "new.txt"])
        #expect(try f.git(["diff", "--cached", "--name-only"]).out == "new.txt")
    }

    /// F3 (b): the body commits on the copy (HEAD moves) and then throws. The copy is still written back, because the
    /// repository moved and the real index is the file that was copied: the index matches the new HEAD, so the user's next
    /// plain `git commit` reverts nothing; the body's error comes out. Before this round the lock was dropped and the old
    /// index stayed, showing the app's commit reversed as staged.
    @Test func throwAfterHeadMovedLeavesTheIndexMatchingHead() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let head = try f.head()
        let capture = HostGitLogCapture()
        await #expect(throws: WriteBackTestFailure.self) {
            try await f.wrap(capture: capture) { index in
                try f.git(["add", "-A"], index: index)
                try f.git(["commit", "-q", "-m", "the app's commit"], index: index)
                throw WriteBackTestFailure()
            }
        }
        #expect(try f.head() != head)
        #expect(try f.git(["diff", "--cached", "--quiet"], allowFailure: true).status == 0)
        #expect(try f.git(["status", "--porcelain"]).out.isEmpty)
        #expect(try f.git(["ls-files"]).out.contains("new.txt"))
        #expect(!f.exists(f.lockPath))
        #expect(f.records().isEmpty)
        #expect(capture.lines.contains { $0.line == "hostgit.index.writeback repo=\(f.hash) site=throw outcome=written" })
    }

    /// The guard beside F3 (b): a body that stages and then throws before any commit (a refusal at `beforeCommit`, a failed
    /// step) leaves the real index byte for byte as it was, as it always did: the repository did not move, so the index
    /// still matches HEAD, and nothing the app staged for a commit it did not make reaches it.
    @Test func throwBeforeTheRepositoryMovedLeavesTheIndexUntouched() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let before = try f.indexBytes()
        let capture = HostGitLogCapture()
        await #expect(throws: WriteBackTestFailure.self) {
            try await f.wrap(capture: capture) { index in
                try f.git(["add", "-A"], index: index)
                throw WriteBackTestFailure()
            }
        }
        #expect(try f.indexBytes() == before)
        #expect(!f.exists(f.lockPath))
        #expect(f.records().isEmpty)
        #expect(capture.lines.contains {
            $0.line == "hostgit.index.writeback repo=\(f.hash) site=throw outcome=skipped reason=not-moved"
        })
    }

    /// F3 (c): the app is killed after git ran (a merge commit made on the copy) and before the write-back. The real index
    /// is the pre-merge one while HEAD is the merge. At launch the write-back is finished through the app's own lock: the
    /// index matches HEAD, the lock is gone, M32's completed line is posted. Before this round the lock stayed and the
    /// index did not follow.
    @Test func killAfterTheBodyIsFinishedAtLaunch() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.git(["checkout", "-q", "-b", "side"])
        try f.write("side.txt", "side\n")
        try f.git(["add", "side.txt"])
        try f.git(["commit", "-q", "-m", "side"])
        try f.git(["checkout", "-q", "main"])
        try f.write("main.txt", "main\n")
        try f.git(["add", "main.txt"])
        try f.git(["commit", "-q", "-m", "main"])
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            try await f.wrap(kill: .afterBody) { index in
                _ = try f.git(["merge", "--no-edit", "--no-ff", "side"], index: index)
            }
        }
        #expect(try f.git(["rev-parse", "--verify", "-q", "HEAD^2"], allowFailure: true).status == 0)
        #expect(f.exists(f.lockPath))
        #expect(try f.git(["diff", "--cached", "--quiet", "HEAD"], allowFailure: true).status != 0)

        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(!f.exists(f.lockPath))
        #expect(try f.git(["diff", "--cached", "--quiet", "HEAD"], allowFailure: true).status == 0)
        #expect(try f.git(["status", "--porcelain"]).out.isEmpty)
        #expect(try f.git(["ls-files"]).out.contains("side.txt"))
        #expect(f.records().isEmpty)
        #expect(f.copies().isEmpty)
        #expect(capture.notices.contains { $0.kind == .indexRecovered && $0.detail == "completed" })
        #expect(capture.lines.contains { $0.line == "hostgit.index.recovered repo=\(f.hash) site=launch outcome=completed" })
    }

    /// A kill after the rename and before the record is removed: launch sees `index` already holding the bytes the record
    /// names, removes the record and posts nothing; the index is not touched again.
    @Test func killAfterTheRenameOnlyClearsTheRecord() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            try await f.wrap(kill: .afterRename) { index in
                try f.git(["add", "-A"], index: index)
                try f.git(["commit", "-q", "-m", "committed"], index: index)
            }
        }
        #expect(!f.exists(f.lockPath))
        #expect(f.records().count == 1)
        let written = try f.indexBytes()
        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(try f.indexBytes() == written)
        #expect(f.records().isEmpty)
        #expect(!capture.notices.contains { $0.kind == .indexRecovered })
        #expect(capture.lines.contains {
            $0.line == "hostgit.index.recovered repo=\(f.hash) site=launch outcome=already-done"
        })
    }

    /// A real index someone else wrote after the copy was made (another writer replaced it while the app's lock was held,
    /// then the app was killed) is never overwritten with the stale copy: launch removes only the app's own lock, keeps
    /// that index (same file, same bytes) and posts M32's rolled-back line.
    @Test func changedIndexIsNeverOverwrittenAtLaunch() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let theirs = try f.indexBytes()
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            try await f.wrap(kill: .afterBody) { index in
                try f.git(["add", "-A"], index: index)
                try f.git(["commit", "-q", "-m", "committed"], index: index)
            }
        }
        let theirInode = try f.replaceIndex(with: theirs)
        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(!f.exists(f.lockPath))
        #expect(try f.indexBytes() == theirs)
        #expect(f.inode(f.gitDirectory + "/index") == theirInode)
        #expect(f.records().isEmpty)
        #expect(capture.notices.contains { $0.kind == .indexRecovered && $0.detail == "rolled-back" })
        #expect(capture.lines.contains {
            $0.line == "hostgit.index.recovered repo=\(f.hash) site=launch outcome=rolled-back"
        })
    }

    /// F3 (b) with an index someone else wrote meanwhile: nothing is written back, the record stays, and the next call on
    /// that index posts M32's rolled-back line and is refused once (`interrupted`); the call after it runs. The other
    /// writer's index is never overwritten.
    @Test func changedIndexAfterAThrowRefusesTheNextCallOnce() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let theirs = try f.indexBytes()
        await #expect(throws: WriteBackTestFailure.self) {
            try await f.wrap { index in
                try f.git(["add", "-A"], index: index)
                try f.git(["commit", "-q", "-m", "committed"], index: index)
                _ = try f.replaceIndex(with: theirs)
                throw WriteBackTestFailure()
            }
        }
        #expect(try f.indexBytes() == theirs)
        #expect(!f.exists(f.lockPath))
        #expect(f.records().count == 1)

        let capture = HostGitLogCapture()
        await #expect(throws: HostGitIndexRefusal.interrupted) {
            try await f.wrap(capture: capture) { _ in Issue.record("the call ran on an index left undone") }
        }
        #expect(capture.notices.contains { $0.kind == .indexRecovered && $0.detail == "rolled-back" })
        #expect(capture.lines.contains { $0.line == "hostgit.index.refused repo=\(f.hash) reason=interrupted" })
        #expect(try f.indexBytes() == theirs)
        #expect(f.records().isEmpty)
        try await f.wrap { index in _ = try f.git(["add", "-A"], index: index) }
        #expect(!f.exists(f.lockPath))
    }

    /// A lock the app cannot prove is its own (its record's lock replaced by another file at `index.lock`) is never
    /// removed: launch leaves it and the record; once the user removes it, the next launch finishes the write-back.
    @Test func foreignLockIsNeverRemoved() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        await #expect(throws: HostGitStaging.SimulatedKill.self) {
            try await f.wrap(kill: .afterBody) { index in
                try f.git(["add", "-A"], index: index)
                try f.git(["commit", "-q", "-m", "committed"], index: index)
            }
        }
        try f.replaceLock(with: "FOREIGN")
        let capture = HostGitLogCapture()
        await f.launch(capture: capture)
        #expect(try String(contentsOfFile: f.lockPath, encoding: .utf8) == "FOREIGN")
        #expect(f.records().count == 1)
        #expect(capture.lines.contains { $0.line == "hostgit.index.recovered repo=\(f.hash) site=launch outcome=deferred" })

        try FileManager.default.removeItem(atPath: f.lockPath)
        await f.launch(capture: capture)
        #expect(f.records().isEmpty)
        #expect(try f.git(["status", "--porcelain"]).out.isEmpty)
        #expect(!f.exists(f.lockPath))
    }

    /// The record of a call that is still running (its `.live` lock held) is never recovered, whoever looks: inside the
    /// body, launch recovery defers it and leaves the call's lock; the call then ends normally.
    @Test func runningCallIsLeftToItself() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let trust = f.trust
        let dataRoot = f.dataRoot
        let lockPath = f.lockPath
        try await f.wrap { index in
            try f.git(["add", "-A"], index: index)
            let outcomes = HostGitIndexWriteBack.recover(dataRoot: dataRoot, trust: trust, now: Date())
            #expect(outcomes == [.deferred])
            #expect(f.exists(lockPath))
            try f.git(["commit", "-q", "-m", "committed"], index: index)
        }
        #expect(try f.git(["status", "--porcelain"]).out.isEmpty)
        #expect(f.records().isEmpty)
        #expect(!f.exists(f.lockPath))
    }

    /// Round 6d, item 2: git reads the copy with the real index's modification time (so its racy-entry check is plain
    /// git's), and the written-back index keeps the time git left on the copy, not the time of the rename. Before this
    /// round the copy was "now" and the index got the rename's time.
    @Test func copyAndWrittenBackIndexCarryGitsTimes() async throws {
        let f = try WriteBackFixture()
        defer { f.remove() }
        try f.write("new.txt", "new\n")
        let indexTime = try f.modified(f.gitDirectory + "/index")
        let gitsTime = Date(timeIntervalSince1970: 1_000_000_000)
        try await f.wrap { index in
            #expect(try f.modified(index) == indexTime)
            try f.git(["add", "-A"], index: index)
            // Stands for the time of git's last write of the copy.
            try FileManager.default.setAttributes([.modificationDate: gitsTime], ofItemAtPath: index)
        }
        #expect(try f.modified(f.gitDirectory + "/index") == gitsTime)
        #expect(try f.git(["ls-files"]).out.contains("new.txt"))
    }
}

// MARK: - Fixture (private to this file)

private struct WriteBackTestFailure: Error {}

private struct WriteBackGitResult {
    let status: Int32
    /// Standard output, trimmed of surrounding whitespace and newlines.
    let out: String
    let errors: String
}

private struct WriteBackGitFailure: Error, CustomStringConvertible {
    let description: String
}

/// A repository with one commit at `<scratch>/repo`, a data root at `<scratch>/data`, and an empty trust snapshot.
private struct WriteBackFixture {
    let scratch: String
    let repo: String
    let dataRoot: URL
    let trust: HostGitTrustSnapshot

    init() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h3-6d-writeback-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = writeBackRealPath(raw)
        repo = scratch + "/repo"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"])
        try git(["config", "user.name", "Write-back Test"])
        try git(["config", "user.email", "writeback@test.invalid"])
        try git(["config", "commit.gpgsign", "false"])
        try write("README.md", "# write-back\n")
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "initial"])
    }

    var gitDirectory: String { repo + "/.git" }
    var commonDirectory: String { repo + "/.git" }
    var lockPath: String { gitDirectory + "/index.lock" }
    var hash: String { HostGitNotices.repositoryHash(commonDirectory: commonDirectory) }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// `withCheckedIndex` on the repository, with this fixture's data root, trust and `capture`, and `kill` as the DEBUG
    /// kill point; `body` gets the copy's path.
    func wrap<T: Sendable>(
        kill: HostGitStaging.TestKillPoint? = nil, capture: HostGitLogCapture = HostGitLogCapture(),
        _ body: @escaping @Sendable (String) async throws -> T
    ) async throws -> T {
        let repo = self.repo
        let trust = self.trust
        let dataRoot = self.dataRoot
        return try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust) {
                try await HostGitNotices.$testCapture.withValue(capture) {
                    try await HostGitStaging.$testKill.withValue(kill) {
                        try await HostGitStaging.withCheckedIndex(
                            workTree: repo, trust: trust, dataRoot: dataRoot, probe: writeBackProbe
                        ) { (indexPath, _) -> T in
                            try await body(indexPath)
                        }
                    }
                }
            }
        }
    }

    /// The launch step, as `recoverInterruptedGitOperations` calls it, with this fixture's trust and `capture`.
    func launch(capture: HostGitLogCapture) async {
        let trust = self.trust
        let dataRoot = self.dataRoot
        await HostGitTrust.$override.withValue(trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await HostGitIndexWriteBack.recoverAtLaunch(dataRoot: dataRoot)
            }
        }
    }

    /// Plain git in the repository; `index` becomes `GIT_INDEX_FILE`. Throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    func git(_ arguments: [String], index: String? = nil, allowFailure: Bool = false) throws -> WriteBackGitResult {
        let result = try writeBackRun(arguments, in: repo, env: index.map { ["GIT_INDEX_FILE": $0] } ?? [:])
        guard result.status == 0 || allowFailure else {
            throw WriteBackGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
        }
        return result
    }

    func head() throws -> String {
        try git(["rev-parse", "HEAD"]).out
    }

    func write(_ relative: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: repo + "/" + relative))
    }

    func indexBytes() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: gitDirectory + "/index"))
    }

    /// Another writer's index: `bytes` written to a new file, renamed onto `index` (a new inode). Its inode.
    @discardableResult
    func replaceIndex(with bytes: Data) throws -> UInt64 {
        let temporary = gitDirectory + "/index.other-writer"
        try bytes.write(to: URL(fileURLWithPath: temporary))
        guard rename(temporary, gitDirectory + "/index") == 0 else {
            throw WriteBackGitFailure(description: "rename failed: errno \(errno)")
        }
        return inode(gitDirectory + "/index") ?? 0
    }

    /// Another process's `index.lock`: created beside the app's, then renamed over it (a different file, a different inode).
    func replaceLock(with text: String) throws {
        let temporary = gitDirectory + "/index.lock.other"
        try Data(text.utf8).write(to: URL(fileURLWithPath: temporary))
        guard rename(temporary, lockPath) == 0 else {
            throw WriteBackGitFailure(description: "rename failed: errno \(errno)")
        }
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func inode(_ path: String) -> UInt64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return UInt64(truncatingIfNeeded: info.st_ino)
    }

    func modified(_ path: String) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    /// The write-back records left in the journal.
    func records() -> [String] {
        let folder = dataRoot.path + "/host-git/index-journal"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".json") }
    }

    /// The files left in the copy folder.
    func copies() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dataRoot.path + "/host-git/index")) ?? []
    }
}

/// `realpath` (the resolver's canonical form; `/var` is `/private/var` on macOS).
private func writeBackRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The wrapper's probe (the build of the profile `S`), through real git: output exactly as git wrote it, a non-zero exit
/// throws, as the runner's `checked` does.
private let writeBackProbe: @Sendable ([String], String) async throws -> String = { arguments, directory in
    let result = try writeBackRun(arguments, in: directory, trimmed: false)
    guard result.status == 0 else {
        throw WriteBackGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.out
}

/// Real git, outside the app's runner: no `GIT_*` from the test process, no user or system config, no prompt, fixed
/// dates.
private func writeBackRun(
    _ arguments: [String], in directory: String, env: [String: String] = [:], trimmed: Bool = true
) throws -> WriteBackGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_AUTHOR_DATE"] = "2026-01-01T00:00:00Z"
    environment["GIT_COMMITTER_DATE"] = "2026-01-01T00:00:00Z"
    for (key, value) in env { environment[key] = value }
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("h3-6d-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("h3-6d-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    let raw = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
    return WriteBackGitResult(
        status: process.terminationStatus,
        out: trimmed ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw,
        errors: (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
}
#endif
