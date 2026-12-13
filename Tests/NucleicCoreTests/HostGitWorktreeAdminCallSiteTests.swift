// Part R7 of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.4 and 5.4 R7): the app's call sites of
// the descriptor-based worktree administration (`HostGitWorktreeAdmin`, `HostGitDescriptorFiles`, part R6), and the
// probe-then-`--force` worktree removals (H3-D90). Real git runs only in throwaway repositories under a fresh temporary
// directory; the fixtures are built with `Process` directly (no system or global config), never through `GitRunner`. The
// file uses links and FIFOs, so it is POSIX only.
//
// Every fixture is a recorded repository `Q/r` inside the agent-writable root `Q` = `<scratch>/q`, with a folder of the
// user's at `<scratch>/outside`, outside every root. The trust snapshot is injected with `HostGitTrust.$override` (and the
// relocator's pending scope with `HostGitTrust.$pending`), so no suite names `.localGitTransport` or `.hostGitTestTrust`.
//
// Suites, by what they wait for besides R7's own call sites:
//   1. `HostGitWorktreeAdminCallSiteTests`: parts B (the location rule, `HostGitTrust`) and R6 only. The relocator's repair
//      runs no git any more, so nothing here reaches the app's runner.
//   2. `HostGitWorktreeAdminCallSiteAfterPartDTests`: these go through `GitWorktreeManager` and `GitPromotion`, whose git
//      calls go through the app's runner: unhardened today, part D's once it is wired (and, through D's profile, part R1).
//      The reclaim also reaches part K0 (`finalize`'s checked index) and the SDK runner `finalize` stages with. No test
//      reaches R1 except through D, so there is no separate R1 suite.
#if !os(Windows)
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
@_spi(HostSafety) import HydrangeaHostSafety

// MARK: - Suite 1: parts B and R6 only

@Suite("Host git worktree administration at the app's call sites: the relocator's repair (part R7)")
struct HostGitWorktreeAdminCallSiteTests {
    /// An agent-written admin directory whose `gitdir` names a folder of the user's: the repair writes only the recorded
    /// worktree's two files, and no `.git` appears in that folder (plain `git worktree repair` wrote one, 3.12.4).
    @Test func relocatorRepairNeverWritesOutsideRecordedWorktrees() async throws {
        let fixture = try R7.Fixture()
        defer { fixture.remove() }
        let kept = try fixture.addWorktree("kept")
        let user = fixture.outside + "/user"
        try R7.write("the user's own notes\n", to: user + "/notes.txt")
        try R7.plantAdmin("evil", in: fixture.common, gitdir: user + "/.git")

        let moved = fixture.root + "/moved/r"
        try FileManager.default.createDirectory(atPath: fixture.root + "/moved", withIntermediateDirectories: true)
        try ProjectRelocator().copyTree(from: fixture.work, to: moved)
        try FileManager.default.removeItem(atPath: fixture.work)
        let newKept = R7.rewrite(kept, from: fixture.work, to: moved)

        try await fixture.inPendingScope(moved) {
            try await ProjectRelocator().repairGit(newRoot: moved, worktreePaths: [newKept])
        }

        #expect(!R7.exists(user + "/.git"))
        #expect(R7.entries(user) == ["notes.txt"])
        #expect(R7.read(newKept + "/.git") == "gitdir: \(moved)/.git/worktrees/kept\n")
        #expect(R7.read(moved + "/.git/worktrees/kept/gitdir") == "\(newKept)/.git\n")
        // The entry of a worktree the app does not record is left as it was, for the user's own `git worktree repair`.
        #expect(R7.read(moved + "/.git/worktrees/evil/gitdir") == "\(user)/.git\n")
    }

}

// MARK: - Suite 2: through the app's runner (part D, and R1 through it)

@Suite("Host git worktree administration at the app's call sites: removals, reconcile and the exclude file (part R7, after part D)")
struct HostGitWorktreeAdminCallSiteAfterPartDTests {
    /// The reclaim of a worktree whose folder is gone drops its registration by descriptor: the honest registration goes,
    /// a locked one stays (as before), and with `<C>/worktrees` swapped for a link to a folder outside nothing there goes.
    @Test func removeWorktreeNeverDeletesOutsideTheRepository() async throws {
        do {
            let fixture = try R7.Fixture()
            defer { fixture.remove() }
            let path = try fixture.addWorktree("gone")
            let worktree = try fixture.worktree(path, branch: "r7/gone")
            try FileManager.default.removeItem(atPath: path)
            try await fixture.trusted {
                try await GitWorktreeManager().reclaim(worktree, in: fixture.project)
            }
            #expect(!R7.exists(fixture.common + "/worktrees/gone"))
        }
        do {
            let fixture = try R7.Fixture()
            defer { fixture.remove() }
            let path = try fixture.addWorktree("locked")
            let worktree = try fixture.worktree(path, branch: "r7/locked")
            try FileManager.default.removeItem(atPath: path)
            try R7.write("kept by the user\n", to: fixture.common + "/worktrees/locked/locked")
            try await fixture.trusted {
                try await GitWorktreeManager().reclaim(worktree, in: fixture.project)
            }
            #expect(R7.exists(fixture.common + "/worktrees/locked/HEAD"))
        }
        do {
            let fixture = try R7.Fixture()
            defer { fixture.remove() }
            let path = try fixture.addWorktree("gone")
            let worktree = try fixture.worktree(path, branch: "r7/gone")
            try FileManager.default.removeItem(atPath: path)
            let registry = fixture.outside + "/registry"
            try FileManager.default.moveItem(atPath: fixture.common + "/worktrees", toPath: registry)
            try FileManager.default.createSymbolicLink(
                atPath: fixture.common + "/worktrees", withDestinationPath: registry)
            // Refused (by the location rule here, or by the runner once part D is wired): either way it may throw.
            _ = try? await fixture.trusted {
                try await GitWorktreeManager().reclaim(worktree, in: fixture.project)
            }
            #expect(R7.exists(registry + "/gone/HEAD"))
            #expect(R7.exists(registry + "/gone/gitdir"))
            #expect(R7.isLink(fixture.common + "/worktrees"))
        }
    }

}

// MARK: - Suite 3: the registry lookup (review 5, note N10)

/// `GitOperationSafety.registeredAdminDirectory` reads `<C>/worktrees/*/gitdir`, files an agent can replace by a FIFO, a
/// link or a huge file. Each lookup runs on a thread of its own with a deadline, so a regression that blocks fails the
/// test (and the FIFO is opened for writing afterwards to let the thread end) instead of hanging the suite.
@Suite("Host git: the registry lookup of a worktree's admin directory (part R7, note N10)")
struct HostGitRegisteredAdminDirectoryTests {
    /// What one lookup did: nil `outcome` when it had not returned by the deadline.
    private struct Lookup {
        var outcome: Result<String?, any Error>?
        var finished: Bool { outcome != nil }
        var failureCode: Int32? {
            guard case .failure(let error)? = outcome else { return nil }
            return (error as? SessionFileOpen.Failure)?.code
        }
        var admin: String? {
            guard case .success(let value)? = outcome else { return nil }
            return value
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<String?, any Error>?
        var value: Result<String?, any Error>? { lock.withLock { stored } }
        func set(_ result: Result<String?, any Error>) { lock.withLock { stored = result } }
    }

    private func lookup(_ worktree: String, in fixture: R7.Fixture, unblocking fifos: [String] = []) async -> Lookup {
        let box = Box()
        let completion = R7.Completion()
        let common = fixture.common
        Thread.detachNewThread {
            box.set(Result { try GitOperationSafety.registeredAdminDirectory(forWorktree: worktree, commonDir: common) })
            completion.finish()
        }
        if !(await completion.wait(seconds: 5)) {
            // A read blocked on a FIFO ends when a writer opens and closes it, so the thread never outlives the test.
            for fifo in fifos { R7.unblock(fifo) }
            _ = await completion.wait(seconds: 5)
        }
        return Lookup(outcome: box.value)
    }

    /// A link as `gitdir` is not followed (`O_NOFOLLOW`): a file outside naming the worktree does not register it, and
    /// neither does a link standing for the admin directory itself (`openDirectory(named:)` and the link check): both
    /// make the lookup throw, never return the link's entry.
    @Test func linkedGitdirAndLinkedAdminDirectoryAreNotFollowed() async throws {
        let fixture = try R7.Fixture()
        defer { fixture.remove() }
        let a = try fixture.addWorktree("a")
        try FileManager.default.removeItem(atPath: a)
        let target = fixture.outside + "/pointer"
        try R7.write("\(a)/.git\n", to: target)
        let gitdir = fixture.common + "/worktrees/a/gitdir"
        try FileManager.default.removeItem(atPath: gitdir)
        try FileManager.default.createSymbolicLink(atPath: gitdir, withDestinationPath: target)
        let viaLink = await lookup(a, in: fixture)
        #expect(viaLink.finished)
        #expect(viaLink.admin == nil)
        #expect(viaLink.failureCode == ELOOP)
        #expect(R7.read(target) == "\(a)/.git\n")

        // A registration that only a link to a folder outside holds (the entry `a` is dropped first, so that nothing
        // else makes the lookup throw).
        try FileManager.default.removeItem(atPath: fixture.common + "/worktrees/a")
        let stolen = fixture.outside + "/admin"
        let ghost = fixture.work + "/.nucleic/worktrees/ghost"
        try R7.write("\(ghost)/.git\n", to: stolen + "/gitdir")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.common + "/worktrees/ghost", withDestinationPath: stolen)
        let viaAdminLink = await lookup(ghost, in: fixture)
        #expect(viaAdminLink.finished)
        #expect(viaAdminLink.admin == nil)
        #expect(viaAdminLink.failureCode == ELOOP)
        #expect(R7.read(stolen + "/gitdir") == "\(ghost)/.git\n")
    }

}

// MARK: - Helpers (private to this file)

private enum R7 {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// A recorded repository `Q/r` (one empty commit on `main`) inside the agent-writable root `Q` = `<scratch>/q`, and a
    /// folder of the user's at `<scratch>/outside`. Every path is canonical (`realpath` of the temporary directory).
    struct Fixture {
        let scratch: String
        let root: String
        let work: String
        let outside: String

        var common: String { work + "/.git" }
        var trust: HostGitTrustSnapshot {
            HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
        }
        var project: Project { Project(name: "r7", rootPath: work, defaultBranch: "main") }
        var promotionRequest: GitPromotion.Request {
            GitPromotion.Request(
                flavor: .branch, root: work, trunkPath: work, trunkBranch: "main", base: "main",
                branchName: "nucleic/promote-r7", workspaceParent: work + "/.nucleic/promotions")
        }

        init() throws {
            scratch = R7.realPath(FileManager.default.temporaryDirectory.path) + "/nucleic-r7-" + UUID().uuidString
            root = scratch + "/q"
            work = root + "/r"
            outside = scratch + "/outside"
            do {
                try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
                try R7.git(["init", "-q", "-b", "main", work], in: work)
                // Repository-local identity, so that the app's own commits (the reclaim's WIP commit) need no user config.
                try R7.git(["config", "user.name", "Nucleic Test"], in: work)
                try R7.git(["config", "user.email", "test@nucleic.invalid"], in: work)
                try R7.git(["config", "commit.gpgsign", "false"], in: work)
                try R7.git(["commit", "-q", "--allow-empty", "-m", "initial"], in: work)
            } catch {
                try? FileManager.default.removeItem(atPath: scratch)
                throw error
            }
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: scratch)
        }

        /// `git worktree add -b r7/<name> <Q/r>/.nucleic/worktrees/<name>`, where the app puts its worktrees; the admin
        /// directory is `<C>/worktrees/<name>`.
        func addWorktree(_ name: String) throws -> String {
            let path = work + "/.nucleic/worktrees/" + name
            try R7.git(["worktree", "add", "-q", "-b", "r7/" + name, path], in: work)
            return path
        }

        func worktree(_ path: String, branch: String) throws -> Worktree {
            let head = try R7.gitOutput(["rev-parse", "HEAD"], in: work)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Worktree(sessionID: SessionID.generate(), path: path, branch: branch, baseSHA: head, createdAt: Date())
        }

        /// `body` with this fixture's trust snapshot.
        func trusted(_ body: () async throws -> Void) async throws {
            try await HostGitTrust.$override.withValue(trust) {
                try await body()
            }
        }

        /// `body` with this fixture's trust snapshot and `newRoot` as the pending root (section 3.2), as the safe move's
        /// caller holds it while the relocated repository is not recorded yet.
        func inPendingScope(_ newRoot: String, _ body: () async throws -> Void) async throws {
            try await HostGitTrust.$override.withValue(trust) {
                try await HostGitTrust.$pending.withValue(newRoot) {
                    try await body()
                }
            }
        }
    }

    /// A git directory's entry `<C>/worktrees/<name>` as an agent would write it, with `gitdir` naming `gitdir`.
    static func plantAdmin(_ name: String, in common: String, gitdir: String) throws {
        let admin = common + "/worktrees/" + name
        try write("\(gitdir)\n", to: admin + "/gitdir")
        try write("../..\n", to: admin + "/commondir")
        try write("ref: refs/heads/main\n", to: admin + "/HEAD")
    }

    /// `path` moved from under `oldRoot` to under `newRoot`.
    static func rewrite(_ path: String, from oldRoot: String, to newRoot: String) -> String {
        path.hasPrefix(oldRoot + "/") ? newRoot + String(path.dropFirst(oldRoot.count)) : path
    }

    static func placeholder(_ text: String, _ root: String) -> String {
        text.replacingOccurrences(of: root, with: "<root>")
    }

    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }

    /// `git <arguments>` in `directory`, with an identity and no hooks or signing; its standard output; throws on a
    /// non-zero exit.
    @discardableResult
    static func gitOutput(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = environment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func git(_ arguments: [String], in directory: String) throws {
        try gitOutput(arguments, in: directory)
    }

    /// The first executable `git` on `PATH`.
    static func realGit() -> String? {
        let search = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for directory in search.split(separator: ":") {
            let candidate = String(directory) + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// Nil for anything that is not a regular file, by `lstat` (a link or a FIFO is never opened).
    static func read(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func makeFIFO(_ path: String) throws {
        guard mkfifo(path, 0o600) == 0 else { throw Failure(description: "mkfifo failed with errno \(errno)") }
    }

    /// Opens and closes the FIFO's write end without blocking, which ends a read blocked on it.
    static func unblock(_ fifo: String) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 { _ = close(descriptor) }
    }

    /// By `lstat`: a link, dangling or not, counts as present.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    static func entries(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    /// A one-shot flag set on one task and awaited on another, with a deadline, never by sleeping: the wait blocks a
    /// thread of its own, not one of the concurrency pool's.
    final class Completion: @unchecked Sendable {
        private let condition = NSCondition()
        private var done = false

        func finish() {
            condition.lock()
            done = true
            condition.broadcast()
            condition.unlock()
        }

        /// True when `finish` was called before the deadline.
        func wait(seconds: TimeInterval) async -> Bool {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    let deadline = Date().addingTimeInterval(seconds)
                    self.condition.lock()
                    while !self.done, self.condition.wait(until: deadline) {}
                    let value = self.done
                    self.condition.unlock()
                    continuation.resume(returning: value)
                }
            }
        }
    }
}
#endif
