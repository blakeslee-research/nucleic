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

// Round 6g of slice H3, writer W3 (.orchestra-notes/h3-6g-plan.md, section 3, W3): the user listing that never makes git
// open a file the repository's config includes (decision a1, RC6f-5), `config.worktree` in the resolver's file checks
// (H3-D150), the carried keys of RC6f-6 (the first `remote.<n>.url`, the LFS push keys), `-`-named remotes from every
// source (H3-D158), the replay of `remote set-url` on a multi-URL remote, and the repository lock's tests (RC-T2, RC-T3).
// Each test names the one edit that makes it fail. Everything lives in a fresh temporary folder with its own data root;
// real git runs only there (bounded, no system config, a global config the test writes or none, except the FIFO test,
// which uses the runner's own inert probe exactly as the app does, with the global file bound through
// `GitRunner.HostGitTestHooks.$userGlobalConfig`). A FIFO is never opened for reading by a test: the FIFO watcher only
// tries a non-blocking open for writing, which succeeds only while some process has the FIFO open for reading. The lock
// tests use their own in-process lock registry (`HostGitRepositoryLock.$testProcess`). No wait is unbounded.

#if DEBUG && !os(Windows)

@Suite("Host git round 6g: the user listing, config.worktree, carried keys, the repository lock", .hostGitTestTrust)
struct HostGitProfileRoundSixGTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: Decision a1 (RC6f-5): the listing inside roots never opens a repository include

    /// A repository inside an agent-writable root whose `<C>/config` includes a FIFO. Its profile is built with the
    /// runner's real inert probe (`GitRunner.inertProbe`, `git --no-pager`, DEBUG probe bound 3 s): it builds with the
    /// user's own global record in `S/global`, and NO process ever opened the FIFO for reading during the build (a
    /// watcher thread tries `open(O_WRONLY | O_NONBLOCK)` every millisecond, which succeeds only while a reader has it
    /// open, and so also lets a reader that did open it go on at once: the test cannot hang). Round 6h (review Y, Y-T1):
    /// no time assertion; `opened == 0` is the proof (the build's duration depends on the machine).
    /// Fails with `HostGitReadRepository.userScopeListing`'s inside-roots branch back to the single
    /// `UserListingCache.listing` (HostGitReadRepository.swift, `userScopeListing`): git lists the repository's config
    /// with its includes in the work tree and opens the FIFO (the watcher counts it). Fails as well with `makeProbe`'s
    /// `--no-pager` removed (GitRunner.swift): listing B reads the pager setting with the repository's includes.
    @Test(.timeLimit(.minutes(1))) func aFifoIncludeNeverReachesTheListing() async throws {
        let scratch = try G6PScratch()
        defer { scratch.remove() }
        let layout = try G6PLayout(scratch)
        let fifo = scratch.path("files/include-pipe")
        try FileManager.default.createDirectory(atPath: scratch.path("files"), withIntermediateDirectories: true)
        guard mkfifo(fifo, 0o600) == 0 else { throw G6PError(description: "mkfifo failed with errno \(errno)") }
        try g6pAppend("[include]\n\tpath = \"\(fifo)\"\n", to: layout.common + "/config")
        let userGlobal = scratch.path("home/gitconfig")
        try g6pWrite("[user]\n\tname = Round Six G User\n", to: userGlobal)

        let watch = G6PFifoWatch(fifo)
        watch.start()
        let result = await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
            await GitRunner.HostGitTestHooks.$probeTimeout.withValue(3) {
                let probe = await GitRunner().inertProbe(trust: layout.trust)
                return await HostGitReadRepository.readLocation(
                    for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
                    dataRoot: layout.dataRoot, probe: probe)
            }
        }
        watch.stop()
        #expect(watch.opened == 0, "a process opened the FIFO the repository's config includes")
        let built = try result.get()
        let global = try g6pListing(built.globalConfigPath)
        #expect(global["user.name"] == ["Round Six G User"], "the user's own global record")
    }

    // MARK: H3-D150: `config.worktree` in the resolver's file checks

    // MARK: RC6f-6 (H3-D145): the first `remote.<n>.url`, the LFS push keys

    // MARK: H3-D158: a `-`-named remote from every source

    // MARK: RC-T2: the data-root wait and the zero bound

    // MARK: RC-T3: a release while the timer is between its sleep and `state`

}

// MARK: - Helpers (this file's own)

private struct G6PError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct G6PScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6g-p-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw G6PError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`): no system config, `global` as the global config, no hooks, `extra`
/// added to the environment; bounded at 60 s (killed after it); output through a file (no pipe to fill).
private enum G6PGit {
    static func output(
        _ arguments: [String], in directory: String, global: String = "/dev/null", extra: [String: String] = [:]
    ) throws -> String {
        let outPath = NSTemporaryDirectory() + "/hostgit-6g-p-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw G6PError(description: "could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = global
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? handle.close()
            throw error
        }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                try? handle.close()
                throw G6PError(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        // As the runner's probe: status 1 of a `config` get form is "not found".
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw G6PError(description: "git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

/// An agent-writable root `<scratch>/<name>-q` (or `<scratch>/q`) holding a recorded repository `…/r` with one commit on
/// `main`, and a data root outside it.
private struct G6PLayout {
    let root: String
    let repo: String
    let dataRoot: URL

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var exemptTrust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: [common])
    }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: G6PScratch, name: String? = nil) throws {
        let prefix = name.map { $0 + "-" } ?? ""
        root = try scratch.directory(prefix + "q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory(prefix + "data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try G6PGit.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try G6PGit.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `git config --file <path> --null --list`, as key → values in file order (a valueless entry is nil). Split as H3-D88
/// says (a test-side copy, so the test does not read the code under test's own parser).
private func g6pListing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try G6PGit.output(["config", "--file", path, "--null", "--list"], in: directory)
    var result: [String: [String?]] = [:]
    for entry in Array(output.utf8).split(separator: 0) {
        guard let newline = entry.firstIndex(of: 0x0A) else {
            result[String(decoding: entry, as: UTF8.self), default: []].append(nil)
            continue
        }
        let key = String(decoding: entry[..<newline], as: UTF8.self)
        result[key, default: []].append(String(decoding: entry[(newline + 1)...], as: UTF8.self))
    }
    return result
}

private func g6pWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func g6pAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

/// Polls `condition` every millisecond for at most 5 s without `Task.sleep` (for a task that may be cancelled). Returns
/// either way; the caller's assertions tell a condition that never held.
private func g6pBlockingWait(_ condition: () -> Bool) {
    for _ in 0..<5_000 {
        if condition() { return }
        usleep(1_000)
    }
}

/// Watches a FIFO from a thread of its own: every millisecond it tries `open(O_WRONLY | O_NONBLOCK)`, which succeeds only
/// while some process has the FIFO open for reading (a reader blocked in its own `open` included); each success is
/// counted and the descriptor closed at once (the reader then reads end-of-file and goes on). It never opens for reading.
private final class G6PFifoWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var finished = false
    private var openedCount = 0
    private let path: String

    init(_ path: String) {
        self.path = path
    }

    func start() {
        let thread = Thread { [self] in
            while !self.isStopping {
                let descriptor = open(self.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
                if descriptor >= 0 {
                    self.lock.withLock { self.openedCount += 1 }
                    _ = close(descriptor)
                }
                usleep(1_000)
            }
            self.lock.withLock { self.finished = true }
        }
        thread.start()
    }

    /// Stops the thread and waits for it (at most 5 s).
    func stop() {
        lock.withLock { stopping = true }
        g6pBlockingWait { lock.withLock { finished } }
    }

    var opened: Int { lock.withLock { openedCount } }

    private var isStopping: Bool { lock.withLock { stopping } }
}

#endif
