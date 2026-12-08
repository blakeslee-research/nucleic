// Round 6l (writer 6l-WA; `.orchestra-notes/h3-6l-wa.md`): the resolver's bounds on the rebase files git reads whole
// (findings RK2-2 and RK2-3 of the round-6k delta review, measured on Apple git 2.54 in `h3-int-6f-facts4.md` groups B).
// - RK2-2: `git branch -D <branch>` and `git fetch <remote> <src>:refs/heads/<dst>` read the rebase state of EVERY worktree
//   whole (`rebase-merge/{head-name,onto,update-refs}`, `rebase-apply/head-name`; a sparse 2 GiB file cost 2 GiB of memory,
//   a FIFO held the call until it was killed). The resolver bounds `rebase-merge/{head-name,onto}` and
//   `rebase-apply/{head-name,onto}` at 4096 bytes and `rebase-merge/update-refs` at 1 MiB in every `<C>/worktrees/<id>` and,
//   from a linked worktree, in the main worktree's git directory (`<C>`), for the verbs that reach
//   `adminStateFilesRefusal` (every form of `branch`, `fetch`, `checkout`, `switch`, `rebase`, the `worktree` verbs, ...;
//   `status` is not one of them).
// - RK2-3: `rebase --abort` reads `rebase-merge/orig-head` and `autostash` whole, `rebase --quit` reads `autostash` whole:
//   `rebase-merge/{orig-head,head,autostash}` and `rebase-apply/{orig-head,autostash}` are held to 4096 bytes in the call's
//   own git directory; the patch files of `rebase-apply/` (honestly large) are NOT bounded.
// Each file: absent is fine, a regular file within the bound is fine, over it `unreadableState`, any other kind
// `linkBelowRoot` (the check is by `fstatat`/`lstat`, nothing is ever opened for reading: a FIFO cannot block it).
// Scratch folders `nucleic-tests-6la-<8 hex>` below `NSTemporaryDirectory()`, removed in `defer`; every big file is SPARSE
// (`truncate(2)`; nothing writes more than a few bytes); real git (only to make the linked worktrees) runs with a temporary
// HOME and `GIT_CONFIG_NOSYSTEM`; nothing touches the real home, data root or control base, and no test leaves a process
// running (the only process a test starts is a bounded `git worktree add`, waited for). Each test names the one-edit revert
// that makes it fail. POSIX and DEBUG only.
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

@Suite("Round 6l (6l-WA): the resolver bounds the rebase files git reads whole", .serialized)
struct HostGitHardeningRoundSixLTests {
    init() { TestProcessGuards.install() }

    /// The call the app makes to delete a chat's branch, as `WorktreeManager` spells it.
    private static let branchDelete = ["branch", "-D", "--end-of-options", "gone"]

    // MARK: RK2-2: other worktrees' rebase state

    /// An 8 KiB `<C>/worktrees/w2/rebase-merge/head-name` makes a `branch -D` (as the app spells it) resolved in `w1` refuse
    /// (`unreadableState`: git would read the file whole), and so a `fetch` into `refs/heads/`; 4096 bytes resolve; a
    /// `status` in `w1` still resolves (it reads no other worktree's rebase state). The same for the three other names
    /// (`rebase-merge/onto`, `rebase-apply/head-name`, `rebase-apply/onto`). The files are sparse.
    /// Revert (row l-sibling-rebase): HostGitLocationResolver.swift `ResolverNames.adminStateFilesRefusal`: the line `if let
    /// refusal = rebaseFilesRefusal(in: admin) { return refusal }` at the end of the loop over the admin directories removed
    /// → the 8 KiB rows resolve and the test FAILS.
    @Test func anOversizedSiblingRebaseFileIsRefused() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        _ = try f.addWorktree("w2")
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "the honest layout")
        for name in ["rebase-merge/head-name", "rebase-merge/onto", "rebase-apply/head-name", "rebase-apply/onto"] {
            let path = f.common + "/worktrees/w2/" + name
            try f.sparseFile(path, size: 4096)
            #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "a sibling \(name) of 4096 bytes")
            try f.truncate(path, to: 8 << 10)
            #expect(
                f.refusal(Self.branchDelete, in: first, trust) == .unreadableState, "a sibling \(name) of 8 KiB")
            #expect(
                f.refusal(["fetch", "origin", "main:refs/heads/x"], in: first, trust) == .unreadableState,
                "a fetch into refs/heads/ with a sibling \(name) of 8 KiB")
            #expect(f.refusal(["status"], in: first, trust) == nil, "status reads no other worktree's \(name)")
            try FileManager.default.removeItem(atPath: path)
        }
    }

    /// A FIFO at a sibling's `rebase-apply/head-name` (git would open it and wait for a writer: measured, a `branch -D`
    /// blocked until killed) is `linkBelowRoot`, and the answer comes at once: the check is by `fstatat` relative to
    /// descriptors opened without following a link, and the file itself is never opened, so the test cannot block.
    /// Revert (row l-sibling-kind): HostGitLocationResolver.swift `ResolverNames.adminStateFilesRefusal`, in
    /// `rebaseFilesRefusal`: the line `guard found.st_mode & S_IFMT == S_IFREG else { return .linkBelowRoot }` made `else {

    // MARK: RK2-3: what `rebase --abort` and `rebase --quit` read

    /// Pin: `rebase-apply/` holds the patch files of the commits being applied, which are honestly large, so they are NOT
    /// bounded: a numbered patch file of 128 MiB (sparse) in the call's own `rebase-apply/` refuses nothing (a `rebase
    /// --abort` and a `status` resolve), nor does one in another worktree's folder for a `branch -D`. The folder walk's
    /// kind checks still apply to it.
    /// Revert (a blanket limit on the folder's files; not a row of the proof table): a size bound added to the rebase
    /// folder walk (`ResolverRefs.treeOutcome(git, [folder], limit:)` given a size) → the 128 MiB row refuses and the test
    /// FAILS.
    @Test func aLargePatchFileOfARebaseApplyFolderIsNotRefused() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        _ = try f.addWorktree("w2")
        try f.sparseFile(f.common + "/worktrees/w1/rebase-apply/0001", size: 128 << 20)
        try f.sparseFile(f.common + "/worktrees/w2/rebase-apply/0001", size: 128 << 20)
        #expect(f.refusal(["rebase", "--abort"], in: first, trust) == nil, "a patch file of 128 MiB, own worktree")
        #expect(f.refusal(["status"], in: first, trust) == nil, "status with a patch file of 128 MiB")
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "a patch file of 128 MiB in a sibling")
    }
}

// MARK: - A real repository

/// `<scratch>/agent/repo` (a recorded repository inside the agent root `<scratch>/agent`) below
/// `<tmp>/nucleic-tests-6la-<8 hex>` (in the file system's spelling); linked worktrees at `<scratch>/agent/<name>`. Plain
/// git with a temporary HOME, bounded (60 s, then terminated).
private final class L1Fixture: Sendable {
    let scratch: String
    let agent: String
    let repo: String
    let realGit: String

    var common: String { repo + "/.git" }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6la-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = L1Fixture.realPath(base)
        agent = scratch + "/agent"
        repo = agent + "/repo"
        try FileManager.default.createDirectory(atPath: agent, withIntermediateDirectories: true)
        guard let found = L1Fixture.findRealGit() else {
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
        let box = L1ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The file at `path` set to `length` bytes (`truncate(2)`: a longer file is sparse).
    func truncate(_ path: String, to length: off_t) throws {
        guard l1Truncate(path, length) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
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
private func l1Truncate(_ path: String, _ length: off_t) -> Int32 {
    truncate(path, length)
}

/// The child, for the watchdog's queue block.
private final class L1ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
