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

    // MARK: Round 6d, item 6 (delta review 7 F6): one deadline per call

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
