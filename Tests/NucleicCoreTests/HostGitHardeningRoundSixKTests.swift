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

    /// `<G>/rebase-merge/head-name` is one line (a ref name): 4096 bytes resolve (with an honest `onto` beside it), 8 KiB is
    /// `unreadableState`. The files are sparse.
    /// Revert (row k-state-g): the same loop removed → the 8 KiB row resolves (the rebase folder's own walk looks at kinds
    /// only) and the test FAILS.
    @Test func anOversizedRebaseHeadNameIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let folder = f.common + "/rebase-merge"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("0123456789012345678901234567890123456789\n".utf8).write(to: URL(fileURLWithPath: folder + "/onto"))
        let headName = folder + "/head-name"
        try f.sparseFile(headName, size: 4096)
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "a head-name of 4096 bytes")
        try f.truncate(headName, to: 8 << 10)
        #expect(f.refusal(["status"], in: f.repo, trust) == .unreadableState, "a head-name of 8 KiB")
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

    /// A `MERGE_HEAD` of an octopus merge of 70 heads of a SHA-256 repository (64 hex digits and a line feed each: 4,550
    /// bytes, over the old 4096 bound) resolves; git reads only its first line. A `MERGE_HEAD` over 64 MiB is refused
    /// beside `FETCH_HEAD` (that row is `HostGitHardeningRoundSixJTests.anOversizedPseudoRefIsRefused`).
    /// Revert (row k-mergehead): HostGitLocationResolver.swift `ResolverNames.pseudoRefsAtLooseRefLimit`: `"MERGE_HEAD"`
    /// put back in the list (and out of `pseudoRefsAtReflogLimit`) → the octopus is `unreadableState` and the test FAILS.
    @Test func aLongOctopusMergeHeadIsNotRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let line = String(repeating: "a", count: 64) + "\n"
        let text = String(repeating: line, count: 70)
        #expect(text.utf8.count == 4_550)
        try Data(text.utf8).write(to: URL(fileURLWithPath: f.common + "/MERGE_HEAD"))
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "an octopus MERGE_HEAD of 4,550 bytes")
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

    /// A linked worktree's call reads the common `HEAD`, too (git lists the worktrees): 4096 bytes resolve, 8 KiB is
    /// `unreadableState`.
    /// Revert (row k-state-common): HostGitLocationResolver.swift `ResolverNames.inspect`: the block `if
    /// location.isLinkedWorktree, !ResolverPath.sameBytes(git, common), let refusal = stateFileRefusal(… "HEAD" …) { … }`
    /// removed → the 8 KiB row resolves and the test FAILS.
    @Test func anOversizedCommonHeadSeenFromALinkedWorktreeIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let tree = try f.addWorktree("w1")
        #expect(f.refusal(["status"], in: tree, trust) == nil)
        let head = f.common + "/HEAD"
        try f.padWithLineFeeds(head, to: 4096)
        #expect(f.refusal(["status"], in: tree, trust) == nil, "a common HEAD of 4096 bytes")
        try f.padWithLineFeeds(head, to: 8 << 10)
        #expect(f.refusal(["status"], in: tree, trust) == .unreadableState, "a common HEAD of 8 KiB")
    }

    /// `<C>/info/grafts` (git reads the whole file) at exactly 1 MiB resolves; 1 MiB + 1 is `unreadableState`. Sparse.
    /// Revert (row k-state-grafts): HostGitLocationResolver.swift `ResolverNames.inspect`: the loop `for file in
    /// boundedCommonStateFiles { … }` removed → the over-the-bound row resolves and the test FAILS.
    @Test func anOversizedGraftsFileIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let grafts = f.common + "/info/grafts"
        #expect(f.refusal(["status"], in: f.repo, trust) == nil)
        try f.sparseFile(grafts, size: HostGitReadRepository.repositoryConfigLimit)
        #expect(f.refusal(["status"], in: f.repo, trust) == nil, "a grafts file of exactly 1 MiB")
        try f.truncate(grafts, to: off_t(HostGitReadRepository.repositoryConfigLimit) + 1)
        #expect(f.refusal(["status"], in: f.repo, trust) == .unreadableState, "a grafts file of 1 MiB + 1")
    }

    /// Another worktree's `HEAD` (git reads every one to tell where a branch is checked out): an 8 KiB
    /// `<C>/worktrees/w2/HEAD` refuses a `fetch` resolved in `w1` (`unreadableState`) and a `worktree list`, and a
    /// `status` in `w1` (which reads no other worktree) still resolves; a `locked` of 1 MiB resolves, 1 MiB + 1 refuses.
    /// Revert (row k-state-sibling): HostGitLocationResolver.swift `resolve`: the line `if let refusal =
    /// ResolverNames.adminStateFilesRefusal(location) { return .failure(refusal) }` removed → the `fetch` rows resolve and
    /// the test FAILS.
    @Test func anOversizedSiblingWorktreeHeadIsRefusedForFetch() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        _ = try f.addWorktree("w2")
        #expect(f.refusal(["fetch", "origin"], in: first, trust) == nil, "the honest layout")
        let head = f.common + "/worktrees/w2/HEAD"
        try f.padWithLineFeeds(head, to: 4096)
        #expect(f.refusal(["fetch", "origin"], in: first, trust) == nil, "a sibling HEAD of 4096 bytes")
        try f.padWithLineFeeds(head, to: 8 << 10)
        #expect(f.refusal(["fetch", "origin"], in: first, trust) == .unreadableState, "a sibling HEAD of 8 KiB")
        #expect(f.refusal(["worktree", "list"], in: first, trust) == .unreadableState, "worktree list reads it too")
        #expect(f.refusal(["status"], in: first, trust) == nil, "status reads no other worktree")
        try f.truncate(head, to: 4096)
        let locked = f.common + "/worktrees/w2/locked"
        try f.sparseFile(locked, size: HostGitReadRepository.repositoryConfigLimit)
        #expect(f.refusal(["fetch", "origin"], in: first, trust) == nil, "a lock reason of exactly 1 MiB")
        try f.truncate(locked, to: off_t(HostGitReadRepository.repositoryConfigLimit) + 1)
        #expect(f.refusal(["fetch", "origin"], in: first, trust) == .unreadableState, "a lock reason of 1 MiB + 1")
    }

    // MARK: the stash's reflog

    /// `<C>/logs/refs/stash` (git reads it backwards for `stash@{n}`, the curve of the HEAD reflog) at exactly 16 MiB
    /// resolves a `stash`; 16 MiB + 1 is `unreadableState`. Sparse.
    /// Revert (row k-stash-16): HostGitLocationResolver.swift `ResolverNames.inspect`: `limit: isStash ?
    /// Self.headReflogLimit : Self.reflogLimit` → `limit: Self.reflogLimit` → the 16 MiB + 1 row resolves and the test
    /// FAILS.
    @Test func anOversizedStashReflogIsRefused() throws {
        let f = try K1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let log = f.common + "/logs/refs/stash"
        #expect(f.refusal(["stash", "list"], in: f.repo, trust) == nil)
        try f.sparseFile(log, size: 16 << 20)
        #expect(f.refusal(["stash", "list"], in: f.repo, trust) == nil, "a stash reflog of exactly 16 MiB")
        try f.truncate(log, to: (16 << 20) + 1)
        #expect(f.refusal(["stash", "list"], in: f.repo, trust) == .unreadableState, "a stash reflog of 16 MiB + 1")
    }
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

    /// The text file at `path` grown to `size` bytes by line feeds after its own text (never NUL bytes: a pointer file
    /// keeps its meaning, only its size changes).
    func padWithLineFeeds(_ path: String, to size: Int) throws {
        var data = try Data(contentsOf: URL(fileURLWithPath: path))
        if data.count < size { data.append(Data(repeating: 0x0A, count: size - data.count)) }
        try data.write(to: URL(fileURLWithPath: path))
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
