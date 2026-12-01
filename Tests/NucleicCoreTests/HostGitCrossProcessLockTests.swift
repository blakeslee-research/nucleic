import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 4a of slice H3, item 1 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.12.2 and 3.12.4; delta review 5,
// N4): the repository lock's cross-process half, a `flock` on `P/.lock`. A `flock` belongs to an open file description, so
// two descriptors opened separately in one process conflict as two processes do. "Another process" is the
// `HostGitRepositoryLock.$testProcess` seam: its own in-process locks, the same `P/.lock`. Bounded waits are tested with a
// short bound passed in (or through `HostGitRepositoryFileLock.$testWaitBound`), never with a sleep. Everything lives in a
// fresh temporary folder; real git runs only there, with no system or user config.

#if DEBUG && !os(Windows)

@Suite("Host git repository lock across processes (round 4a, item 1)")
struct HostGitCrossProcessLockTests {
    /// Two holders through two descriptors: the second fails at its bound (one `hostgit.profile.busy` line) and saw the
    /// lock held; once the first lets go, or its descriptor is closed as by a process that dies, the second takes it at
    /// once. Protects `HostGitRepositoryFileLock.acquire` (the poll, the bound, the line) and `release`.
    @Test func secondHolderFailsAtTheBoundAndGetsTheLockOnceReleased() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        let dataRoot = scratch.dataRoot
        let capture = HostGitLogCapture()
        let contended = LockHashes()
        try await HostGitNotices.$testCapture.withValue(capture) {
            try await HostGitRepositoryLock.forRepository(hash: key).withLock(dataRoot: dataRoot, site: "first") {
                // Round 6d (item 6, delta review 7 F6, T5): at the bound `repositoryBusy` (M26), was `buildFailed`.
                await #expect(throws: HostGitProfileFailure.repositoryBusy) {
                    try await otherProcess {
                        try await HostGitRepositoryFileLock.$testOnContention.withValue({ contended.append($0) }) {
                            try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                                dataRoot: dataRoot, site: "second", bound: 0.05
                            ) { 1 }
                        }
                    }
                }
            }
        }
        #expect(contended.all == [key])
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.profile.busy repo=\(key.prefix(8)) site=second waitedMs=")
        })
        #expect(!capture.lines.contains { $0.line.contains("site=first") })
        #expect(LockScratch.isRegularFile(scratch.folder + "/.lock"))
        #expect(LockScratch.mode(scratch.folder + "/.lock") == 0o600)

        // Released by the first holder: the other process takes it with no wait.
        let taken = try await otherProcess {
            try await HostGitRepositoryLock.forRepository(hash: key).withLock(dataRoot: dataRoot, site: "after", bound: 0) {
                2
            }
        }
        #expect(taken == 2)

        // A holder whose descriptor is closed without `release()` (a process that dies): the kernel lets go.
        let lock = HostGitRepositoryLock.forRepository(hash: key)
        try await lock.withLock { () async throws -> Void in
            var file = await lock.takeFileLock(dataRoot: dataRoot, site: "dies", bound: 0)
            #expect(file != nil)
            let whileHeld = try? await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: dataRoot, site: "blocked", bound: 0) { 3 }
            }
            withExtendedLifetime(file) {}
            #expect(whileHeld == nil)
            file = nil
            let afterExit = try await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: dataRoot, site: "free", bound: 0) { 4 }
            }
            #expect(afterExit == 4)
        }
    }

    /// The order rule. `P/.lock` is never taken by a task that does not hold the in-process lock, and a task waiting for
    /// the in-process lock holds no `P/.lock` meanwhile, so another process takes it at once. Protects `takeFileLock`'s
    /// check and `withLock(dataRoot:…)`'s order (in-process first).
    @Test func fileLockIsTakenOnlyAfterTheInProcessLock() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        let dataRoot = scratch.dataRoot
        let lock = HostGitRepositoryLock.forRepository(hash: key)

        // Nobody holds the in-process lock: refused at once, nothing created.
        let capture = HostGitLogCapture()
        let refused = await HostGitNotices.$testCapture.withValue(capture) {
            await lock.takeFileLock(dataRoot: dataRoot, site: "unordered", bound: 0)
        }
        #expect(refused == nil)
        #expect(capture.lines.contains { $0.line == "hostgit.profile.lock repo=\(key.prefix(8)) site=unordered reason=order" })
        #expect(!LockScratch.exists(scratch.folder))

        // A second task waits for the in-process lock (the hook says so) while the first holds it without `P/.lock`.
        let (waits, waited) = AsyncStream<String>.makeStream()
        let second: Task<Int, Error> = await lock.withLock { () async -> Task<Int, Error> in
            let task = Task {
                try await HostGitRepositoryLock.$testOnWait.withValue({ waited.yield($0) }) {
                    try await lock.withLock(dataRoot: dataRoot, site: "second") { 2 }
                }
            }
            var iterator = waits.makeAsyncIterator()
            #expect(await iterator.next() == key)
            let other = try? await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: dataRoot, site: "other", bound: 0) { 3 }
            }
            #expect(other == 3, "the waiting task held P/.lock before the in-process lock")
            return task
        }
        #expect(try await second.value == 2)
    }

    /// `P/.lock` as a link (to a file, dangling) or as a FIFO: refused at once, never followed, never blocking; the
    /// target is neither written nor created. Protects `attempt`'s `O_NOFOLLOW | O_NONBLOCK` open and its regular-file
    /// check.
    @Test func lockFileThatIsALinkOrNotAFileIsRefused() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        let dataRoot = scratch.dataRoot
        try FileManager.default.createDirectory(atPath: scratch.folder, withIntermediateDirectories: true)
        let lockPath = scratch.folder + "/.lock"
        let outside = scratch.root + "/outside"
        try Data("keep\n".utf8).write(to: URL(fileURLWithPath: outside))
        let missing = scratch.root + "/missing"
        let capture = HostGitLogCapture()

        for target in [outside, missing] {
            try FileManager.default.createSymbolicLink(atPath: lockPath, withDestinationPath: target)
            await HostGitNotices.$testCapture.withValue(capture) {
                await #expect(throws: HostGitProfileFailure.buildFailed) {
                    try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                        dataRoot: dataRoot, site: "link", bound: 5) { 1 }
                }
            }
            #expect(LockScratch.isLink(lockPath))
            try FileManager.default.removeItem(atPath: lockPath)
        }
        #expect(String(decoding: try Data(contentsOf: URL(fileURLWithPath: outside)), as: UTF8.self) == "keep\n")
        #expect(!LockScratch.exists(missing))
        #expect(capture.lines.filter {
            $0.line == "hostgit.profile.lock repo=\(key.prefix(8)) site=link reason=link"
        }.count == 2)

        #expect(mkfifo(lockPath, 0o600) == 0)
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitProfileFailure.buildFailed) {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: dataRoot, site: "fifo", bound: 5) { 1 }
            }
        }
        #expect(capture.lines.contains { $0.line == "hostgit.profile.lock repo=\(key.prefix(8)) site=fifo reason=not-file" })
    }

    /// The builder's slow path waits for `P/.lock` held by another process, and at the bound fails as an unavailable
    /// profile (LOG13 `build-failed` plus one busy line) without writing `S`; once released, the same call builds.
    /// Protects the `takeFileLock` call on `buildOrRefresh`'s slow path.
    @Test func buildWaitsForAnotherProcessAndFailsAtTheBound() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let location = try scratch.repository()
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        let folder = scratch.hostGit + "/" + key
        let trust = scratch.trust(recorded: [location.commonDirectory])
        let capture = HostGitLogCapture()
        let contended = LockHashes()
        try await HostGitNotices.$testCapture.withValue(capture) {
            try await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: scratch.dataRoot, site: "other"
                ) { () async -> Void in
                    let result = await HostGitRepositoryLock.$testProcess.withValue(nil) {
                        await HostGitRepositoryFileLock.$testWaitBound.withValue(0.05) {
                            await HostGitRepositoryFileLock.$testOnContention.withValue({ contended.append($0) }) {
                                await scratch.readLocation(location, trust: trust)
                            }
                        }
                    }
                    // Round 6d (item 6, F6, T5): `repositoryBusy` (M26: another copy of Nucleic is working here), was
                    // `buildFailed` ("the copy couldn't be written").
                    #expect(result == .failure(.repositoryBusy))
                }
            }
        }
        #expect(contended.all == [key])
        #expect(!LockScratch.exists(folder + "/main"))
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.busy repo=\(hash) site=build ") })
        #expect(capture.lines.contains {
            $0.line == "hostgit.read.profile repo=\(hash) event=fallback reason=busy dropped=0"
        })

        let built = try await scratch.readLocation(location, trust: trust).get()
        #expect(LockScratch.isRegularFile(built.commonDirectory + "/config"))
    }

    /// The launch sweep leaves a folder another process holds (tried once, one busy line) and removes it, `.lock` last,
    /// once free. Protects `sweepUnrecordedRepositories`'s `withLock(dataRoot:…bound: 0…)` and
    /// `removeRepositoryFolder`.
    @Test func launchSweepLeavesAFolderAnotherProcessHolds() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        try FileManager.default.createDirectory(atPath: scratch.folder + "/main/info", withIntermediateDirectories: true)
        try Data("[core]\n".utf8).write(to: URL(fileURLWithPath: scratch.folder + "/main/config"))
        let none = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let capture = HostGitLogCapture()
        let kept = try await HostGitNotices.$testCapture.withValue(capture) {
            try await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                    dataRoot: scratch.dataRoot, site: "other"
                ) { () async -> Int in
                    await HostGitRepositoryLock.$testProcess.withValue(nil) {
                        await HostGitTrust.$override.withValue(none) {
                            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: scratch.dataRoot)
                        }
                    }
                }
            }
        }
        #expect(kept == 0)
        #expect(LockScratch.exists(scratch.folder + "/main/config"))
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.busy repo=\(key.prefix(8)) site=sweep ") })

        let removed = await HostGitTrust.$override.withValue(none) {
            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: scratch.dataRoot)
        }
        #expect(removed == 1)
        #expect(!LockScratch.exists(scratch.folder))
    }

    // MARK: Round 6d, item 6 (delta review 7 F6): one deadline per call

    /// The deadline is `context.started + bound`: a context whose start lies two minutes back, with a bound of one
    /// minute, tries `P/.lock` once while another process holds it and answers `busy` at once (before this round the
    /// bound restarted at the file wait, and the context had no start: this wait took the whole minute). Protects
    /// `HostGitRepositoryFileLock.acquireOutcome`'s limit and `takeFileLockOutcome`.
    @Test func aDeadlineAlreadyPastTriesOnceAndIsBusy() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        let dataRoot = scratch.dataRoot
        let lock = HostGitRepositoryLock.forRepository(hash: key)
        let contended = LockHashes()
        try await otherProcess {
            try await HostGitRepositoryLock.forRepository(hash: key).withLock(dataRoot: dataRoot, site: "other") {
                () async -> Void in
                await HostGitRepositoryLock.$testProcess.withValue(nil) {
                    await lock.withLock { () async -> Void in
                        var context = HostGitRepositoryFileLock.Context.current
                        context.bound = 60
                        context.started = DispatchTime.now().uptimeNanoseconds &- 120_000_000_000
                        context.onContention = { contended.append($0) }
                        let clock = ContinuousClock()
                        let begun = clock.now
                        let outcome = await lock.takeFileLockOutcome(dataRoot: dataRoot, site: "late", context: context)
                        if case .busy = outcome {} else { Issue.record("expected busy, got \(outcome)") }
                        #expect(clock.now - begun < .seconds(30), "it waited instead of trying once")
                    }
                }
            }
        }
        #expect(contended.all == [key], "tried exactly once and found it held")
    }

    /// `withLock(dataRoot:…)` takes its deadline BEFORE the in-process wait: a call that waited 300 ms in-process behind a
    /// holder of this process, with a bound of 200 ms, finds `P/.lock` held by another process and fails at once with
    /// `repositoryBusy`; its busy line says it waited at least 300 ms in all. Before this round the 200 ms started at the
    /// file wait (`waitedMs` about 200, and N queued calls waited N times the bound). Protects `withLock(dataRoot:…)`'s
    /// context taken before `withLock(_:)`.
    @Test func theInProcessWaitCountsAgainstTheDeadline() async throws {
        let scratch = try LockScratch()
        defer { scratch.remove() }
        let key = scratch.key
        let dataRoot = scratch.dataRoot
        let lock = HostGitRepositoryLock.forRepository(hash: key)
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            try await otherProcess {
                try await HostGitRepositoryLock.forRepository(hash: key).withLock(dataRoot: dataRoot, site: "other") {
                    () async throws -> Void in
                    try await HostGitRepositoryLock.$testProcess.withValue(nil) {
                        let (waits, waited) = AsyncStream<String>.makeStream()
                        let queued: Task<Void, Never> = await lock.withLock { () async -> Task<Void, Never> in
                            let task = Task {
                                await HostGitNotices.$testCapture.withValue(capture) {
                                    await HostGitRepositoryLock.$testOnWait.withValue({ waited.yield($0) }) {
                                        _ = await #expect(throws: HostGitProfileFailure.repositoryBusy) {
                                            try await lock.withLock(dataRoot: dataRoot, site: "queued", bound: 0.2) { 1 }
                                        }
                                    }
                                }
                            }
                            var iterator = waits.makeAsyncIterator()
                            _ = await iterator.next()
                            // The in-process holder works for 300 ms: longer than the queued call's whole bound.
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            return task
                        }
                        await queued.value
                    }
                }
            }
        }
        let busy = try #require(capture.lines.first {
            $0.line.hasPrefix("hostgit.profile.busy repo=\(key.prefix(8)) site=queued waitedMs=")
        })
        let waitedMs = Int(busy.line.split(separator: "=").last.map(String.init) ?? "") ?? 0
        #expect(waitedMs >= 300, "the in-process wait was not counted: waitedMs=\(waitedMs)")
    }
}

// MARK: - Helpers (private to this file)

/// Runs `body` as "another app process": its own in-process repository locks, the same `P/.lock`.
private func otherProcess<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
    try await HostGitRepositoryLock.$testProcess.withValue("other-app-process") {
        try await body()
    }
}

/// The hashes a contention hook reported, from any thread.
private final class LockHashes: @unchecked Sendable {
    private let lock = NSLock()
    private var hashes: [String] = []

    func append(_ hash: String) { lock.withLock { hashes.append(hash) } }
    var all: [String] { lock.withLock { hashes } }
}

/// A fresh temporary folder: a data root `<root>/data`, an agent-writable root `<root>/agent`, a home with an empty
/// global config, and a repository key no real repository has.
private final class LockScratch: Sendable {
    let root: String
    let key: String

    var dataRoot: URL { URL(fileURLWithPath: root + "/data", isDirectory: true) }
    var hostGit: String { root + "/data/host-git" }
    /// `P` of `key`.
    var folder: String { hostGit + "/" + key }
    var agent: String { root + "/agent" }
    var home: String { root + "/home" }

    init() throws {
        let base = NSTemporaryDirectory() + "/nucleic-lock-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        root = LockScratch.canonical(base)
        key = HostGitProfile.repositoryKey(commonDirectory: "/nucleic-tests/\(UUID().uuidString)/.git")
        for path in [root + "/data", root + "/agent", root + "/home"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        try Data().write(to: URL(fileURLWithPath: root + "/home/gitconfig"))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    func trust(recorded: [String]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    var environment: [String: String] {
        var environment: [String: String] = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": home + "/gitconfig",
            "GIT_TERMINAL_PROMPT": "0", "LANG": "C",
        ]
        if let temporary = ProcessInfo.processInfo.environment["TMPDIR"] { environment["TMPDIR"] = temporary }
        return environment
    }

    /// The builder's probe: git run directly with this folder's environment.
    var probe: @Sendable ([String], String) async throws -> String {
        let environment = self.environment
        return { arguments, cwd in
            let result = try LockScratch.git(arguments, cwd: cwd, environment: environment)
            guard result.status == 0 else { throw LockGitFailure(arguments: arguments, stderr: result.stderr) }
            return result.stdout
        }
    }

    /// A repository with one commit at `<agent>/repo`; its main checkout's location.
    func repository() throws -> HostGitLocation {
        let workTree = agent + "/repo"
        try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
        for arguments in [
            ["init", "-q", "-b", "main"], ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                            "commit", "-q", "--allow-empty", "-m", "init"],
        ] {
            let result = try LockScratch.git(arguments, cwd: workTree, environment: environment)
            guard result.status == 0 else { throw LockGitFailure(arguments: arguments, stderr: result.stderr) }
        }
        let canonical = LockScratch.canonical(workTree)
        return HostGitLocation(
            workTree: canonical, gitDirectory: canonical + "/.git", commonDirectory: canonical + "/.git",
            isLinkedWorktree: false)
    }

    func readLocation(
        _ location: HostGitLocation, trust: HostGitTrustSnapshot
    ) async -> Result<HostGitReadLocation, HostGitProfileFailure> {
        await HostGitReadRepository.readLocation(
            for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: false, dataRoot: dataRoot,
            probe: probe)
    }

    static func git(
        _ arguments: [String], cwd: String, environment: [String: String]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    static func mode(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & 0o777
    }
}

private struct LockGitFailure: Error, CustomStringConvertible {
    let arguments: [String]
    let stderr: String
    var description: String { "git \(arguments.joined(separator: " ")): \(stderr)" }
}

#endif
