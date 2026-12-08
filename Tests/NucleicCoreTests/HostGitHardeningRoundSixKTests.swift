// Round 6k (writer 6k-W1; `.orchestra-notes/h3-6k-w1.md`, plan section 4 "6k-W1" (g)): the resolver's size bounds on the
// state files git reads whole (RJ1-1, RJ1-3, RJ1-8; decision H3-D219).
// - `sequencer/todo`, `rebase-merge/{git-rebase-todo,done}` at 64 MiB; `BISECT_START`, `rebase-merge/{head-name,onto}`,
//   `rebase-apply/{head-name,onto}` and the common `HEAD` seen from a linked worktree at 4096 bytes; `info/grafts` at 1 MiB;
//   each regular or absent (another kind is `linkBelowRoot`).
// - `<C>/worktrees/<id>/{HEAD,gitdir}` at 4096 bytes and `locked` at 1 MiB for the verbs that read other worktrees.
// - The stash's reflog at 16 MiB (the HEAD reflog's bound); `MERGE_HEAD` leaves the 4096 list (it is bounded at 64 MiB
//   with `FETCH_HEAD`: an octopus merge of a SHA-256 repository is longer than 4096 bytes).
// Scratch folders `nucleic-tests-6k1-<8 hex>` below `NSTemporaryDirectory()`, removed in `defer`; the size tests use SPARSE
// files only (nothing writes more than 1 MiB); real git runs with a temporary HOME and `GIT_CONFIG_NOSYSTEM`; nothing
// touches the real home, data root or control base, and no test leaves a process running. Each test names the one-edit
// revert that makes it fail. POSIX and DEBUG only.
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

@Suite("Round 6k (6k-W1): the resolver bounds git's state files", .serialized)
struct HostGitHardeningRoundSixKTests {
    init() { TestProcessGuards.install() }

    // MARK: git's state files in G

    /// `<G>/sequencer/todo` (one line per commit of a cherry-pick or revert) at exactly 64 MiB resolves; 64 MiB + 1 is
    /// `unreadableState` (M37'). The file is sparse.
    /// Revert (row k-state-g): HostGitLocationResolver.swift `ResolverNames.inspect`: the loop `for file in
    /// boundedGitStateFiles { … }` removed → the over-the-bound row resolves and the test FAILS.
    @Test func anOversizedSequencerTodoIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let todo = f.common + "/sequencer/todo"
        #expect(f.refusal(["status"], in: f.repo, trust) == nil)
        try f.sparseFile(todo, size: 64 << 20)
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "a sequencer todo of exactly 64 MiB")
        try f.truncate(todo, to: (64 << 20) + 1)
        #expect(f.refusal(["status"], in: f.repo, trust) == .unreadableState, "a sequencer todo of 64 MiB + 1")
    }

    /// A FIFO at `<G>/BISECT_START` (git would open it and wait for a writer) is `linkBelowRoot`, and nothing here opens it:
    /// the answer comes at once, no process or thread is left blocked.
    /// Revert (row k-state-kind): HostGitLocationResolver.swift `ResolverNames.stateFileRefusal`: the arm `default: return
    /// .linkBelowRoot` made `default: return nil` → the FIFO resolves and the test FAILS.
    @Test func aFifoAtBisectStartIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        #expect(f.refusal(["status"], in: f.repo, trust) == nil)
        try #require(mkfifo(f.common + "/BISECT_START", 0o600) == 0, "mkfifo failed")
        #expect(f.refusal(["status"], in: f.repo, trust) == .linkBelowRoot, "a FIFO at BISECT_START")
        try FileManager.default.removeItem(atPath: f.common + "/BISECT_START")
        try f.sparseFile(f.common + "/BISECT_START", size: 40)
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "an honest BISECT_START")
    }

    /// Pin: an honest large rebase todo (1 MiB of `pick <oid> <subject>` lines, about 14,000 commits) is not refused.
    @Test func anHonestLargeRebaseTodoIsNotRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let folder = f.common + "/rebase-merge"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let line = "pick 0123456789012345678901234567890123456789 a commit subject of a normal length\n"
        let piece = String(repeating: line, count: (1 << 20) / line.utf8.count + 1)
        try Data(piece.utf8).write(to: URL(fileURLWithPath: folder + "/git-rebase-todo"))
        #expect(try f.size(folder + "/git-rebase-todo") >= 1 << 20)
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "a rebase todo of 1 MiB")
    }

    // MARK: git's state files in C

    // MARK: the stash's reflog

}

// MARK: - A real repository

/// `<scratch>/agent/repo` (a recorded repository inside the agent root `<scratch>/agent`) below
/// `<tmp>/nucleic-tests-6k1-<8 hex>` (in the file system's spelling); linked worktrees at `<scratch>/agent/<name>`. Plain
/// git with a temporary HOME, bounded (60 s, then terminated).
private final class K1Fixture: Sendable {
    let scratch: String
    let agent: String
    let repo: String
    let realGit: String

    var common: String { repo + "/.git" }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6k1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = K1Fixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        try FileManager.default.createDirectory(atPath: agent, withIntermediateDirectories: true)
        guard let found = K1Fixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH")
        }
        realGit = found
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    /// The refusal `resolve` gives for `args` run in `directory`, nil when it resolves.
    func refusal(_ args: [String], in directory: String, _ trust: HostGitTrustSnapshot) -> HostGitLocationRefusal? {
        switch HostGitLocationResolver.resolve(cwd: directory, args: args, callerEnvironment: [:], trust: trust) {
        case .failure(let refusal): return refusal
        case .success: return nil
        }
    }

    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try plain(["commit", "-q", "--allow-empty", "-m", "initial"])
    }

    /// A linked worktree `<agent>/<name>` on a new branch of the same name; its path.
    func addWorktree(_ name: String) throws -> String {
        let path = agent + "/" + name
        try plain(["worktree", "add", "-q", path, "-b", name])
        return path
    }

    /// Plain git in the repository; throws on a non-zero exit. Bounded: 60 s, then terminated.
    @discardableResult
    func plain(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = K1ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func size(_ path: String) throws -> off_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_size
    }

    /// The file at `path` set to `length` bytes (`truncate(2)`: a longer file is sparse).
    func truncate(_ path: String, to length: off_t) throws {
        guard k1Truncate(path, length) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A new SPARSE regular file of `size` bytes at `path` (the folder above it is made when missing).
    func sparseFile(_ path: String, size: Int) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: path, contents: nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try truncate(path, to: off_t(size))
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}

/// `truncate(2)` under a name that does not collide with the fixture's own `truncate(_:to:)`.
private func k1Truncate(_ path: String, _ length: off_t) -> Int32 {
    truncate(path, length)
}

/// The child, for the watchdog's queue block.
private final class K1ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
