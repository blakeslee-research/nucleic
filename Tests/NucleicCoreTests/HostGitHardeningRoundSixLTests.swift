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

    /// The same from a linked worktree against the MAIN worktree's rebase state: the common directory itself holds the
    /// main worktree's `rebase-merge/` and `rebase-apply/`, and git reads them in every worktree's `branch -D`. An 8 KiB
    /// `<C>/rebase-merge/onto` refuses the call in `w1`, 4096 bytes resolve, `status` in `w1` still resolves.
    /// Revert (row l-main-rebase): HostGitLocationResolver.swift `ResolverNames.adminStateFilesRefusal`: the block `if
    /// location.isLinkedWorktree, !ResolverPath.sameBytes(location.gitDirectory, location.commonDirectory) { … }` removed
    /// → the 8 KiB row resolves and the test FAILS.
    @Test func anOversizedMainWorktreeRebaseFileIsRefusedFromALinkedWorktree() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "the honest layout")
        let onto = f.common + "/rebase-merge/onto"
        try f.sparseFile(onto, size: 4096)
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "the main worktree's onto of 4096 bytes")
        try f.truncate(onto, to: 8 << 10)
        #expect(
            f.refusal(Self.branchDelete, in: first, trust) == .unreadableState,
            "the main worktree's onto of 8 KiB, seen from w1")
        #expect(f.refusal(["status"], in: first, trust) == nil, "status in w1 reads no rebase state of the main worktree")
    }

    /// A FIFO at a sibling's `rebase-apply/head-name` (git would open it and wait for a writer: measured, a `branch -D`
    /// blocked until killed) is `linkBelowRoot`, and the answer comes at once: the check is by `fstatat` relative to
    /// descriptors opened without following a link, and the file itself is never opened, so the test cannot block.
    /// Revert (row l-sibling-kind): HostGitLocationResolver.swift `ResolverNames.adminStateFilesRefusal`, in
    /// `rebaseFilesRefusal`: the line `guard found.st_mode & S_IFMT == S_IFREG else { return .linkBelowRoot }` made `else {
    /// continue }` → the FIFO resolves and the test FAILS (by value; nothing opens the FIFO either way).
    @Test func aFifoAtASiblingRebaseFileIsRefusedWithoutBeingOpened() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        _ = try f.addWorktree("w2")
        let folder = f.common + "/worktrees/w2/rebase-apply"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try #require(mkfifo(folder + "/head-name", 0o600) == 0, "mkfifo failed")
        #expect(f.refusal(Self.branchDelete, in: first, trust) == .linkBelowRoot, "a FIFO at a sibling's head-name")
        #expect(f.refusal(["status"], in: first, trust) == nil, "status reads no other worktree's rebase state")
        try FileManager.default.removeItem(atPath: folder + "/head-name")
        try f.sparseFile(folder + "/head-name", size: 40)
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "an honest head-name")
    }

    /// `rebase-merge/update-refs` (git reads it whole: measured 2 GiB for a sparse 2 GiB file) is bounded at 1 MiB in
    /// another worktree: exactly 1 MiB resolves, 1 MiB + 1 refuses (`unreadableState`) a `branch -D` in `w1`.
    /// Revert: the same as `anOversizedSiblingRebaseFileIsRefused` (row l-sibling-rebase), or the row `(["rebase-merge",
    /// "update-refs"], …)` removed from `ResolverNames.otherWorktreeRebaseFiles` → the 1 MiB + 1 row resolves and the test
    /// FAILS.
    @Test func aSiblingUpdateRefsFileIsBoundedAtOneMebibyte() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        _ = try f.addWorktree("w2")
        let limit = HostGitReadRepository.repositoryConfigLimit
        let path = f.common + "/worktrees/w2/rebase-merge/update-refs"
        try f.sparseFile(path, size: limit)
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "an update-refs of exactly 1 MiB")
        try f.truncate(path, to: off_t(limit) + 1)
        #expect(f.refusal(Self.branchDelete, in: first, trust) == .unreadableState, "an update-refs of 1 MiB + 1")
        // The main worktree's, seen from `w1`, is the same rule.
        try FileManager.default.removeItem(atPath: path)
        let main = f.common + "/rebase-merge/update-refs"
        try f.sparseFile(main, size: limit)
        #expect(f.refusal(Self.branchDelete, in: first, trust) == nil, "the main worktree's update-refs of 1 MiB")
        try f.truncate(main, to: off_t(limit) + 1)
        #expect(
            f.refusal(Self.branchDelete, in: first, trust) == .unreadableState,
            "the main worktree's update-refs of 1 MiB + 1")
    }

    /// The call's own worktree: its `rebase-merge/update-refs` is read whole by `branch -D` and a fetch into
    /// `refs/heads/` too, and is held to 1 MiB with the other state files of its git directory, for every call made there
    /// (`status` included): exactly 1 MiB resolves, 1 MiB + 1 is `unreadableState`.
    /// Revert (row l-own-update-refs): HostGitLocationResolver.swift `ResolverNames.boundedGitStateFiles`: the row
    /// `(["rebase-merge", "update-refs"], …)` removed → the 1 MiB + 1 row resolves and the test FAILS.
    @Test func theOwnWorktreeUpdateRefsFileIsBoundedAtOneMebibyte() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        let limit = HostGitReadRepository.repositoryConfigLimit
        let path = f.common + "/worktrees/w1/rebase-merge/update-refs"
        try f.sparseFile(path, size: limit)
        #expect(f.refusal(["status"], in: first, trust) == nil, "an update-refs of exactly 1 MiB")
        try f.truncate(path, to: off_t(limit) + 1)
        #expect(f.refusal(["status"], in: first, trust) == .unreadableState, "an update-refs of 1 MiB + 1")
    }

    // MARK: RK2-3: what `rebase --abort` and `rebase --quit` read

    /// In a chat's worktree (`w1`), each of `rebase-merge/{orig-head,head,autostash}` and `rebase-apply/{orig-head,
    /// autostash}` (one object id each; `rebase --abort` reads `orig-head` and `autostash` whole, `rebase --quit` reads
    /// `autostash` whole) at 4096 bytes resolves a `rebase --quit` and a `rebase --abort`, at 8 KiB each is
    /// `unreadableState`. The files are sparse.
    /// Revert (row l-rebase-abort-files): HostGitLocationResolver.swift `ResolverNames.boundedGitStateFiles`: the five rows
    /// `rebase-merge/{orig-head,head,autostash}` and `rebase-apply/{orig-head,autostash}` removed → the 8 KiB rows resolve
    /// and the test FAILS.
    @Test func anOversizedRebaseObjectIdFileRefusesAQuitAndAnAbort() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let first = try f.addWorktree("w1")
        #expect(f.refusal(["rebase", "--quit"], in: first, trust) == nil, "the honest layout")
        let names = [
            "rebase-merge/orig-head", "rebase-merge/head", "rebase-merge/autostash", "rebase-apply/orig-head",
            "rebase-apply/autostash",
        ]
        for name in names {
            let path = f.common + "/worktrees/w1/" + name
            try f.sparseFile(path, size: 4096)
            #expect(f.refusal(["rebase", "--quit"], in: first, trust) == nil, "\(name) of 4096 bytes: quit")
            #expect(f.refusal(["rebase", "--abort"], in: first, trust) == nil, "\(name) of 4096 bytes: abort")
            try f.truncate(path, to: 8 << 10)
            #expect(f.refusal(["rebase", "--quit"], in: first, trust) == .unreadableState, "\(name) of 8 KiB: quit")
            #expect(f.refusal(["rebase", "--abort"], in: first, trust) == .unreadableState, "\(name) of 8 KiB: abort")
            try FileManager.default.removeItem(atPath: path)
        }
    }

    /// The autostash of a rebase of the repository's own checkout (`<C>/rebase-merge/autostash`, where the main worktree's
    /// git directory is the common directory): 8 KiB refuses a `rebase --quit` there, 4096 bytes resolve.
    /// Revert (row l-rebase-abort-files): as above.
    @Test func anOversizedAutostashRefusesAQuitInTheMainCheckout() throws {
        let f = try L1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust()
        let autostash = f.common + "/rebase-merge/autostash"
        try f.sparseFile(autostash, size: 4096)
        #expect(f.refusal(["rebase", "--quit"], in: f.repo, trust) == nil, "an autostash of 4096 bytes")
        try f.truncate(autostash, to: 8 << 10)
        #expect(f.refusal(["rebase", "--quit"], in: f.repo, trust) == .unreadableState, "an autostash of 8 KiB")
    }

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
