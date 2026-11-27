// Round 6h, wiring B (writer 6h-wiring-B; `.orchestra-notes/h3-6h-wiring-b.md`): four things the round's main writers found
// between their scopes, and one line.
//
// - Item 1 (review Z, Z6g-17): `ProjectRelocator.verify` no longer fails a move because git's `-z` worktree list cannot be
//   read (one bad admin entry refuses the whole list): each given path is then checked on its own, link-free and bounded.
// - Item 2: a porcelain call that THROWS after git ran (W1's output limit, a time-out, a cancellation) is cleaned up as
//   that site's failed result is. Two pins for `integrate`'s rebase, whose throw the journal's recovery already undoes;
//   three tests for `updateFromParent`, which was the one site left mid-merge.
// - Item 3: `commitIsSigned` reads at most 1 MiB of a commit object.
// - Item 4: `sessionFileOwner` reads at most 64 KiB.
// - Item 5 (audit AU-3): the journal's squash rollback removes `SQUASH_MSG` through `removeSquashMessage(in:)`.
//
// Real git in throwaway repositories. Set-up steps that stand for the user's or an agent's own git use plain git through
// `WB.git`, bounded (30 s, then killed). Where a call must throw AFTER git ran, a stand-in `git` (`WBStandIn`, as round 6h's
// runner tests use one) logs every call's arguments, runs the real git, then prints 256 KiB against the runner's DEBUG
// limit of 64 KiB (`GitRunner.HostGitTestHooks.capturedOutputLimit`); the runner kills it and throws
// `HostGitRefusal.outputTooLarge`. The proof is always the error or the repository's state, never the time taken. POSIX
// and DEBUG only (task-local seams). Every suite carries `.hostGitTestTrust` (an isolated data root, a home that is not
// the developer's) and `.localGitTransport`; the relocator's suite injects its trust snapshot with `HostGitTrust.$override`.
// Temporary folders: `GitTestRepo`'s, or `nucleic-tests-6hwb-…`. Each test's comment names the one-edit revert that makes
// it fail.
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

// MARK: - Helpers

private struct WBFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A value a `@Sendable` seam records and the test reads.
private final class WBBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    func set(_ value: Value) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private enum WB {
    static let identity = [
        "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
    ]

    /// Plain git (never the app's runner), with a fixed identity, no system or global config, no editor. Bounded: killed
    /// after 30 seconds. Returns the status and the trimmed stdout; throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    static func git(
        _ arguments: [String], in directory: String, allowFailure: Bool = false
    ) throws -> (status: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + identity + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment.removeValue(forKey: key) }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        process.environment = environment
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6hwb-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + 30) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw WBFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw WBFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    /// `realpath` of `path`, or `path` when it cannot be resolved.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A fresh scratch folder `nucleic-tests-6hwb-<tag>-…`, in `realpath`'s spelling.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6hwb-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return realPath(raw)
    }

    /// `lstat`: any entry, a dangling link included.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    static func tip(_ ref: String, in directory: String) throws -> String {
        try git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    /// The git directory of the checkout at `workTree` (a linked worktree's admin directory), absolute.
    static func gitDir(of workTree: String) throws -> String {
        try git(["rev-parse", "--absolute-git-dir"], in: workTree).out
    }

    /// Writes `name` with `contents` in the checkout at `directory`, commits it on whatever branch is checked out there,
    /// and returns the new commit.
    @discardableResult
    static func commit(_ name: String, _ contents: String, message: String, in directory: String) throws -> String {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try git(["add", "--", name], in: directory)
        try git(["commit", "-q", "-m", message], in: directory)
        return try tip("HEAD", in: directory)
    }

    /// The journal's records of `kind` for the repository at `root`.
    static func records(kind: String, in root: String) async throws -> [GitOperationRecord] {
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        return try journal.entries().compactMap { entry in
            if case .record(let record) = entry, record.kind == kind { return record }
            return nil
        }
    }

    /// A chat worktree off `main` whose branch changed `f.txt` one way while `main` changed it another: rebasing the chat
    /// onto `main`, or merging `main` into the chat, stops on a conflict.
    static func conflictingChat(_ repo: GitTestRepo, slug: String) async throws -> (project: Project, worktree: Worktree) {
        let project = repo.project()
        let worktree = try await GitWorktreeManager().create(for: .generate(), in: project, base: "main", slug: slug)
        try commit("f.txt", "chat\n", message: "chat side", in: worktree.path)
        try commit("f.txt", "main\n", message: "main side", in: repo.root)
        return (project, worktree)
    }

    /// Whether `error` is the runner's autostash refusal (M16), thrown before git runs.
    static func isAutostashRefusal(_ error: any Error) -> Bool {
        guard let refusal = error as? HostGitRefusal else { return false }
        if case .autostashPresent = refusal { return true }
        return false
    }
}

/// A stand-in `git` below `<tmp>/nucleic-tests-6hwb-standin-…/bin`: for every call it logs its arguments, sources
/// `action.sh` when there is one (a test's `case` on the arguments, which may run the real git itself and exit), then
/// `exec`s the real git. Immutable, so a test can hand it to a task.
private final class WBStandIn: Sendable {
    let folder: String
    let log: String
    let action: String
    let realGit: String
    let executable: String

    var runner: GitRunner { GitRunner(executable: executable) }

    /// A POSIX command that prints 256 KiB of NUL bytes on standard output: four times the DEBUG limit the tests bind.
    static let flood = "/bin/dd if=/dev/zero bs=1024 count=256 2>/dev/null"
    /// The DEBUG limit of every captured stream while a flood runs (`capturedOutputLimit`).
    static let limit = 64 << 10

    init() throws {
        let base = try WB.scratch("standin")
        guard let found = WBStandIn.findRealGit() else {
            try? FileManager.default.removeItem(atPath: base)
            throw WBFailure("git: not found on PATH (the stand-in needs a real git)")
        }
        folder = base
        log = base + "/calls.log"
        action = base + "/action.sh"
        executable = base + "/bin/git"
        realGit = found
        do {
            try FileManager.default.createDirectory(atPath: base + "/bin", withIntermediateDirectories: true)
            let script = """
                #!/bin/sh
                {
                  echo "CALL"
                  for a in "$@"; do printf 'ARG %s\\n' "$a"; done
                  echo "END"
                } >> '\(log)'
                if [ -f '\(action)' ]; then . '\(action)'; fi
                exec '\(realGit)' "$@"

                """
            try script.write(toFile: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        } catch {
            try? FileManager.default.removeItem(atPath: base)
            throw error
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// The test's action: shell text sourced before the real git runs (a `case " $* " in … esac`).
    func setAction(_ script: String) throws {
        try (script + "\n").write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The logged calls whose arguments include every one of `words`, each as a whole argument.
    func calls(with words: [String]) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { call in words.allSatisfy { call.contains($0) } }
    }

    static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return WB.realPath(candidate) }
        }
        return nil
    }
}

/// A repository `Q/r` (on `main`, one commit) inside the agent-writable root `Q` = `<scratch>/q`, and a folder of the
/// user's at `<scratch>/outside`, outside every root. Every path is in `realpath`'s spelling.
private struct WBRootFixture {
    let scratch: String
    let root: String
    let work: String
    let outside: String

    var common: String { work + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }

    init() throws {
        scratch = try WB.scratch("root")
        root = scratch + "/q"
        work = root + "/r"
        outside = scratch + "/outside"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            try WB.git(["init", "-q", "-b", "main", work], in: work)
            try WB.git(["config", "user.name", "Nucleic Test"], in: work)
            try WB.git(["config", "user.email", "test@nucleic.invalid"], in: work)
            try WB.git(["config", "commit.gpgsign", "false"], in: work)
            try WB.commit("a.txt", "base\n", message: "initial", in: work)
        } catch {
            try? FileManager.default.removeItem(atPath: scratch)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trusted<T>(_ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    /// `git worktree add` of `<work>/.nucleic/worktrees/<name>` on a new branch; its path.
    func addWorktree(_ name: String) throws -> String {
        let path = work + "/.nucleic/worktrees/" + name
        try WB.git(["worktree", "add", "-q", "-b", "wb/" + name, path], in: work)
        return path
    }

    /// Makes git's `-z` list unreadable for the app: the admin entry `name`'s `gitdir` names a path holding a byte that
    /// is not UTF-8 (git prints it as it is; the app's parser refuses the whole list).
    func spoilEntry(_ name: String) throws {
        let bytes = Array((outside + "/wb-").utf8) + [0xFF] + Array("/.git\n".utf8)
        try Data(bytes).write(to: URL(fileURLWithPath: common + "/worktrees/" + name + "/gitdir"))
    }

    /// Whether git's list is unreadable for the app right now (the precondition of the fallback's tests).
    func listIsUnreadable() async -> Bool {
        do {
            _ = try await trusted { try await GitPromotionSafety.worktrees(in: work, git: GitRunner()) }
            return false
        } catch let error as GitPromotionError {
            if case .worktreesUnreadable = error { return true }
            return false
        } catch {
            return false
        }
    }

    static func notLinked(_ path: String) -> GitError {
        GitError.commandFailed(command: "git worktree verify", status: 1, stderr: "worktree not linked after move: \(path)")
    }
}

// MARK: - Item 1 (Z6g-17): the move's verification when git's worktree list cannot be read

@Suite("round 6h wiring B: the move's verification without git's worktree list", .hostGitTestTrust, .localGitTransport)
struct ProjectRelocatorVerifyRoundSixHWiringTests {
    /// Two worktrees; the admin entry of one names a path that is not UTF-8, so git's list cannot be read. `verify` of the
    /// other worktree passes: its `.git` names its own entry and the entry names it back, and `status` runs there.
    /// Before: `verify` threw the list's `worktreesUnreadable`, and the move of the project failed (with W5's
    /// `anUnreadableWorktreeListNoLongerStopsTheMove`).
    /// Revert: ProjectRelocator.swift `verify`: the `do`/`catch` around `GitPromotionSafety.worktrees` → a plain
    /// `let listed = try await GitPromotionSafety.worktrees(in: newRoot, git: git)` (the fallback gone).
    @Test func anUnreadableListStillVerifiesAWorktreeThatLinksBack() async throws {
        let f = try WBRootFixture()
        defer { f.remove() }
        let a = try f.addWorktree("a")
        _ = try f.addWorktree("b")
        try f.spoilEntry("b")
        let unreadable = await f.listIsUnreadable()
        try #require(unreadable, "git's list stayed readable: the test proves nothing")
        try await f.trusted {
            try await ProjectRelocator().verify(newRoot: f.work, worktreePaths: [a])
        }
    }

    /// With the list unreadable, a worktree whose `.git` names ANOTHER entry (`b`, whose `gitdir` names `b`) fails the
    /// verification exactly as a worktree missing from the list does.
    /// Revert: ProjectRelocator.swift `linksBackOnItsOwn`: its final `return HostPathBytes.same(backLink, expected)` →
    /// `return true` (git's `status` then runs in `a` with `b`'s admin entry, and passes).
    @Test func anUnreadableListRefusesAWorktreeThatNamesAnotherEntry() async throws {
        let f = try WBRootFixture()
        defer { f.remove() }
        let a = try f.addWorktree("a")
        _ = try f.addWorktree("b")
        _ = try f.addWorktree("z")
        try f.spoilEntry("z")
        try Data("gitdir: \(f.common)/worktrees/b\n".utf8).write(to: URL(fileURLWithPath: a + "/.git"))
        let unreadable = await f.listIsUnreadable()
        try #require(unreadable, "git's list stayed readable: the test proves nothing")
        await #expect(throws: WBRootFixture.notLinked(a)) {
            try await f.trusted { try await ProjectRelocator().verify(newRoot: f.work, worktreePaths: [a]) }
        }
    }

    /// With the list unreadable, a worktree whose `.git` is a link (to a file of the user's holding the right pointer) fails
    /// the verification: the pointer is never read through a link.
    /// Revert: ProjectRelocator.swift `linksBackOnItsOwn`: `HostGitDescriptorFiles.readRegularFile(named: ".git", …)` →
    /// `try? Data(contentsOf: URL(fileURLWithPath: walked + "/.git"))` (follows the link; the check then passes and the
    /// error is no longer the verification's own).
    @Test func anUnreadableListRefusesAWorktreeWhoseGitIsALink() async throws {
        let f = try WBRootFixture()
        defer { f.remove() }
        let a = try f.addWorktree("a")
        _ = try f.addWorktree("z")
        try f.spoilEntry("z")
        let pointer = f.outside + "/pointer"
        try FileManager.default.copyItem(atPath: a + "/.git", toPath: pointer)
        try FileManager.default.removeItem(atPath: a + "/.git")
        try FileManager.default.createSymbolicLink(atPath: a + "/.git", withDestinationPath: pointer)
        let unreadable = await f.listIsUnreadable()
        try #require(unreadable, "git's list stayed readable: the test proves nothing")
        await #expect(throws: WBRootFixture.notLinked(a)) {
            try await f.trusted { try await ProjectRelocator().verify(newRoot: f.work, worktreePaths: [a]) }
        }
    }

    /// Pin: with a readable list, a path git does not list fails as before (same error), and a listed one passes.
    @Test func aReadableListIsUsedAsBefore() async throws {
        let f = try WBRootFixture()
        defer { f.remove() }
        let a = try f.addWorktree("a")
        let plain = f.work + "/.nucleic/worktrees/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let unreadable = await f.listIsUnreadable()
        try #require(!unreadable, "git's list is unreadable: this pin is about a readable one")
        try await f.trusted { try await ProjectRelocator().verify(newRoot: f.work, worktreePaths: [a]) }
        await #expect(throws: WBRootFixture.notLinked(plain)) {
            try await f.trusted { try await ProjectRelocator().verify(newRoot: f.work, worktreePaths: [a, plain]) }
        }
    }
}

// MARK: - Item 2: a porcelain call that throws after git ran

@Suite("round 6h wiring B: a porcelain call that throws after git ran", .hostGitTestTrust, .localGitTransport)
struct HostGitThrownPorcelainRoundSixHWiringTests {
    /// `integrate(.rebase)`: git's rebase stops on a conflict, then the call is cut at the output limit (the runner kills
    /// git and throws). The ship ends with no rebase in progress, the chat's branch where it was and its HEAD on it, a
    /// clean worktree, no journal record left, and the caller receives `outputTooLarge`. Pin: the throw reaches
    /// `integrate`'s outer `catch`, whose `settle` runs the journal's own proven abort (`reconcileIntegration`: a rebase
    /// whose `orig-head` is the journaled source commit), then rethrows the original error.
    /// Revert (proof): WorktreeManager.swift `integrate`, the final `catch`: `if lease.isHeld { _ = try await
    /// reconciler.settle(lease) }` removed → the rebase stays in progress.
    @Test func aRebaseCutAtTheLimitAfterItStoppedIsAborted() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (project, wt) = try await WB.conflictingChat(repo, slug: "wb-rebase-cut")
        let chatRef = "refs/heads/" + wt.branch
        let before = try WB.tip(chatRef, in: repo.root)
        try standIn.setAction("""
            case " $* " in *" rebase "*" --end-of-options "*) '\(standIn.realGit)' "$@"; \(WBStandIn.flood); exit 1 ;; esac
            """)
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(WBStandIn.limit) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
                }
            }
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "the ship did not throw")
        #expect((error as? HostGitRefusal) == .outputTooLarge, "\(error)")
        try #require(!standIn.calls(with: ["rebase", "--end-of-options"]).isEmpty, "the rebase never ran")
        let gitDir = try WB.gitDir(of: wt.path)
        #expect(!WB.exists(gitDir + "/rebase-merge") && !WB.exists(gitDir + "/rebase-apply"), "a rebase is in progress")
        #expect(!standIn.calls(with: ["rebase", "--abort"]).isEmpty, "no abort ran")
        #expect(try WB.tip(chatRef, in: repo.root) == before)
        #expect(try WB.git(["symbolic-ref", "HEAD"], in: wt.path).out == chatRef)
        #expect(try WB.git(["status", "--porcelain"], in: wt.path).out.isEmpty)
        #expect(try await WB.records(kind: GitOperationRecord.integrateKind, in: repo.root).isEmpty)
    }

    /// `integrate(.rebase)`: right before the rebase is called, a `MERGE_AUTOSTASH` appears in the chat's git folder, so the
    /// runner refuses the rebase BEFORE git runs (M16). The stand-in then takes it away again at the next spawn (the
    /// journal's first look), so an abort, had one been tried, would have run. None runs: git is never started with
    /// `rebase` at all, the chat's branch is where it was, and the caller receives the refusal. Pin: the journal aborts
    /// only a rebase in progress whose `orig-head` is the journaled source commit, so nothing that ran triggers it.
    /// Revert (proof): GitOperationJournal.swift `reconcileIntegration`, `if sourceProbe.blockers.contains(
    /// .operationInProgress("rebase"))` → `if true` with the `orig-head` guard removed → a `rebase --abort` is spawned.
    @Test func aRebaseRefusedBeforeGitRunsIsNotAborted() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (project, wt) = try await WB.conflictingChat(repo, slug: "wb-rebase-refused")
        let chatRef = "refs/heads/" + wt.branch
        let before = try WB.tip(chatRef, in: repo.root)
        let gitDir = try WB.gitDir(of: wt.path)
        let plant = gitDir + "/MERGE_AUTOSTASH"
        let mainTip = try WB.tip("main", in: repo.root)
        let planted = WBBox(false)
        let removed = WBBox(false)
        let capture = HostGitLogCapture()
        let atSite: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.rebase", !planted.value else { return }
            try? Data((mainTip + "\n").utf8).write(to: URL(fileURLWithPath: plant))
            planted.set(true)
        }
        let atSpawn: @Sendable (String) -> Void = { _ in
            guard planted.value, !removed.value else { return }
            // Round 6i (class T): since H3-D182 (Z6h-2) the ship spawns reads between the site and the rebase (the chat
            // branch's tip), so "the next spawn" is no longer the journal's first look. The plant goes at the first spawn
            // AFTER the runner refused the rebase (its M16 notice is posted then), which is the journal's first look.
            guard capture.notices.contains(where: { $0.kind == .autostashPresent }) else { return }
            try? FileManager.default.removeItem(atPath: plant)
            removed.set(true)
        }
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(atSite) {
                try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(atSpawn) {
                    try await HostGitNotices.$testCapture.withValue(capture) {
                        try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
                    }
                }
            }
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "the ship did not throw")
        #expect(WB.isAutostashRefusal(error), "\(error)")
        try #require(planted.value && removed.value, "the plant was not made and taken away")
        #expect(standIn.calls(with: ["rebase"]).isEmpty, "git ran a rebase: the refused call, or an abort")
        #expect(try WB.tip(chatRef, in: repo.root) == before)
        #expect(!WB.exists(gitDir + "/rebase-merge"))
    }

    /// `updateFromParent`: git's merge of the parent stops on a conflict (`MERGE_HEAD` written), then the call is cut at
    /// the output limit. The chat is no longer in the middle of a merge (`reset --merge` ran, as on the conflict path),
    /// its branch and file are as before, and the caller receives `outputTooLarge`.
    /// Before: the throw went straight out; the chat's worktree stayed mid-merge with nothing journaled (both callers use
    /// `try?`), and its next turn's commit was refused (M17).
    /// Revert: WorktreeManager.swift `updateFromParent`, the generic `catch`: the `if mergeHeadBefore == false, …
    /// { … endAppMerge … }` block removed (the catch only rethrows) → `MERGE_HEAD` stays.
    @Test func aParentMergeCutAfterItStoppedIsEnded() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (_, wt) = try await WB.conflictingChat(repo, slug: "wb-update-cut")
        let chatRef = "refs/heads/" + wt.branch
        let before = try WB.tip(chatRef, in: repo.root)
        try standIn.setAction("""
            case " $* " in *" merge "*" --no-edit "*) '\(standIn.realGit)' "$@"; \(WBStandIn.flood); exit 1 ;; esac
            """)
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(WBStandIn.limit) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: [])
                }
            }
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "the update did not throw")
        #expect((error as? HostGitRefusal) == .outputTooLarge, "\(error)")
        try #require(!standIn.calls(with: ["merge", "--no-edit"]).isEmpty, "the merge never ran")
        let gitDir = try WB.gitDir(of: wt.path)
        #expect(!WB.exists(gitDir + "/MERGE_HEAD"), "the chat was left in the middle of a merge")
        #expect(!standIn.calls(with: ["reset", "--merge"]).isEmpty, "the merge was not ended")
        #expect(try WB.tip(chatRef, in: repo.root) == before)
        #expect(WB.read(wt.path + "/f.txt") == "chat\n")
        #expect(try WB.git(["status", "--porcelain"], in: wt.path).out.isEmpty)
    }

    /// `updateFromParent`: an agent's own merge is already in progress in the chat (`MERGE_HEAD`), and a
    /// `MERGE_AUTOSTASH` makes the runner refuse the app's merge BEFORE git runs. The agent's merge is left alone: no
    /// `reset --merge`, `MERGE_HEAD` still there, and the caller receives the refusal.
    /// Revert: WorktreeManager.swift `updateFromParent`, the generic `catch`: `if mergeHeadBefore == false,` dropped from
    /// the condition (only "present now" checked) → the agent's merge is ended.
    @Test func anAgentsMergeInProgressIsLeftAloneWhenGitNeverRan() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (_, wt) = try await WB.conflictingChat(repo, slug: "wb-update-refused")
        let gitDir = try WB.gitDir(of: wt.path)
        let mainTip = try WB.tip("main", in: repo.root)
        try Data((mainTip + "\n").utf8).write(to: URL(fileURLWithPath: gitDir + "/MERGE_HEAD"))
        try Data((mainTip + "\n").utf8).write(to: URL(fileURLWithPath: gitDir + "/MERGE_AUTOSTASH"))
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: [])
            }
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "the update did not throw")
        #expect(WB.isAutostashRefusal(error), "\(error)")
        #expect(standIn.calls(with: ["merge", "--no-edit"]).isEmpty, "git ran the app's merge")
        #expect(standIn.calls(with: ["reset", "--merge"]).isEmpty, "the agent's merge was ended")
        #expect(WB.exists(gitDir + "/MERGE_HEAD"))
    }

    /// `updateFromParent`: the pre-check inside the wrapper refuses (HEAD re-pointed at another branch right before it), and
    /// at that moment a `MERGE_HEAD` appears (an agent's merge starting). The refusal came before git ran: no `reset
    /// --merge`, `MERGE_HEAD` stays, and the caller receives `HostGitUnexpectedHead`.
    /// Revert: WorktreeManager.swift `updateFromParent`: the `catch let refusal as HostGitUnexpectedHead { throw refusal }`
    /// clause removed → the generic `catch` sees `MERGE_HEAD` new and ends it.
    @Test func aPreCheckRefusalEndsNoMerge() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (_, wt) = try await WB.conflictingChat(repo, slug: "wb-update-precheck")
        try WB.git(["branch", "wb-other"], in: wt.path)
        let chat = wt.path
        let gitDir = try WB.gitDir(of: chat)
        let mainTip = try WB.tip("main", in: repo.root)
        let fired = WBBox(false)
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "updateFromParent", !fired.value else { return }
            fired.set(true)
            _ = try? WB.git(["symbolic-ref", "HEAD", "refs/heads/wb-other"], in: chat)
            try? Data((mainTip + "\n").utf8).write(to: URL(fileURLWithPath: gitDir + "/MERGE_HEAD"))
        }
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await HostGitPlumbingCommit.$testBeforePorcelainHeadCheck.withValue(hook) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: [])
                }
            }
        } catch {
            thrown = error
        }
        try #require(fired.value, "the site was never reached")
        let error = try #require(thrown, "the update did not throw")
        #expect(error is HostGitUnexpectedHead, "\(error)")
        #expect(standIn.calls(with: ["reset", "--merge"]).isEmpty, "a merge was ended after a refusal before git ran")
        #expect(WB.exists(gitDir + "/MERGE_HEAD"))
    }
}

// MARK: - Item 3: the signing note reads at most 1 MiB of a commit object

@Suite("round 6h wiring B: the signing note reads at most 1 MiB of a commit", .hostGitTestTrust, .localGitTransport)
struct HostGitSigningNoteRoundSixHWiringTests {
    /// Makes the chat's branch tip a commit that carries a `gpgsig` header (a placeholder, not a signature) over the
    /// chat's own tree, with `bodyBytes` bytes of message body; returns its id. Same tree, so the worktree stays clean.
    static func signedLookingTip(of worktree: Worktree, bodyBytes: Int, scratch: String) throws -> String {
        let chat = worktree.path
        let tip = try WB.tip("HEAD", in: chat)
        let tree = try WB.git(["rev-parse", "--verify", tip + "^{tree}"], in: chat).out
        var object = "tree \(tree)\nparent \(tip)\n"
            + "author Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
            + "committer Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
            + "gpgsig -----BEGIN SSH SIGNATURE-----\n placeholder-not-a-signature\n -----END SSH SIGNATURE-----\n"
            + "\nwb signed-looking commit\n"
        if bodyBytes > 0 {
            let line = String(repeating: "w", count: 63) + "\n"
            object += "\n" + String(repeating: line, count: max(1, bodyBytes / 64))
        }
        let file = scratch + "/commit-object"
        try Data(object.utf8).write(to: URL(fileURLWithPath: file))
        let id = try WB.git(["hash-object", "-t", "commit", "-w", "--literally", file], in: chat).out
        try WB.git(["update-ref", "refs/heads/" + worktree.branch, id, tip], in: chat)
        return id
    }

    /// A chat tip of 2 MiB (a huge message) that carries a signature header lands by fast-forward; its object is not read
    /// past 1 MiB, so it reads as unsigned. The ship itself lands.
    /// Round 6i (Z6h-6; class T, supervisor's grant): the rebase arm never posts the note any more (a commit this call did
    /// not create is not vouched for), so the proof of the limit moved to `commitIsSigned` itself, which is asked directly
    /// (it is what `integrate` asks for a commit it created). The ship is still run, and still reports no note.
    /// Revert (row i-signed-limit): WorktreeManager.swift `commitIsSigned`: `outputLimit: 1 << 20` removed (a `cat-file`
    /// outside the profile keeps 8 MiB) → the object is read whole and the direct answer is `true`.
    @Test func aCommitObjectOverOneMiBGivesNoSigningNote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try WB.scratch("signed")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let project = repo.project()
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "wb-signed-big")
        let id = try Self.signedLookingTip(of: wt, bodyBytes: 2 << 20, scratch: scratch)
        #expect(await manager.commitIsSigned(id, in: wt.path) == false, "a commit object over 1 MiB was read whole")
        let noted = WBBox<String?>(nil)
        let result = try await manager.integrate(
            wt, in: project, into: "main", strategy: .rebase, onSigned: { commit in noted.set(commit) })
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(landed == id)
        #expect(noted.value == nil, "a commit object over 1 MiB was read whole")
    }

    /// The same commit with a short message: `commitIsSigned` recognises the header (the test above proves the limit, not a
    /// broken reading), but the rebase arm lands a commit this call did not create, so NO note is posted.
    /// Round 6i (Z6h-6; class T, supervisor's grant): the old expectation was `noted.value == id` (the note, for a rebase
    /// of a chat tip that merely looked signed); it is now `nil`: the plan's own inversion for the rebase arm. The positive
    /// statement (a commit this call created DOES give the note) is `onlyACommitThisCallMadeIsCalledSigned`
    /// (HostGitCallSitesRoundSixITests). The header-recognition pin is kept as the direct `commitIsSigned == true`.
    @Test func aSignedLookingCommitGivesTheNote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try WB.scratch("signed")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let project = repo.project()
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "wb-signed-small")
        let id = try Self.signedLookingTip(of: wt, bodyBytes: 0, scratch: scratch)
        #expect(await manager.commitIsSigned(id, in: wt.path), "the header was not recognised")
        let noted = WBBox<String?>(nil)
        let result = try await manager.integrate(
            wt, in: project, into: "main", strategy: .rebase, onSigned: { commit in noted.set(commit) })
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(landed == id)
        #expect(noted.value == nil, "a rebase landed a commit this call did not create, and it was called signed")
    }
}

// MARK: - Item 4: a file's trunk owner reads at most 64 KiB

@Suite("round 6h wiring B: a file's trunk owner reads at most 64 KiB", .hostGitTestTrust, .localGitTransport)
struct NvrsionOwnerLimitRoundSixHWiringTests {
    /// A branch `wb-trunk` whose newest commit changing `a.txt` carries `trailers` as its last paragraph.
    static func trunk(_ repo: GitTestRepo, trailers: [String], scratch: String) throws {
        try WB.git(["checkout", "-q", "-b", "wb-trunk"], in: repo.root)
        try Data("landed\n".utf8).write(to: URL(fileURLWithPath: repo.root + "/a.txt"))
        try WB.git(["add", "--", "a.txt"], in: repo.root)
        let message = scratch + "/message"
        try Data(("wb landing\n\n" + trailers.joined(separator: "\n") + "\n").utf8)
            .write(to: URL(fileURLWithPath: message))
        try WB.git(["commit", "-q", "-F", message], in: repo.root)
        try WB.git(["checkout", "-q", "main"], in: repo.root)
    }

    /// A trailer block inflated past 64 KiB (3,000 `Nucleic-Session` values, about 150 KiB, the chat's own among them) is
    /// not read whole: the file has no owner, so no chat ships it (every caller keeps a file only when its owners name
    /// the chat).
    /// Revert: NvrsionTrunk.swift `sessionFileOwner`: `, outputLimit: 64 << 10` removed → the 3,000 values are returned.
    @Test func anInflatedTrailerBlockIsNotReadWhole() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try WB.scratch("owner")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let trailers = (0..<3_000).map { index in
            "Nucleic-Session: wb-session-" + String(repeating: "0", count: 32) + String(index)
        }
        try Self.trunk(repo, trailers: trailers, scratch: scratch)
        let owners = await NvrsionTrunk().sessionFileOwner(trunkBranch: "wb-trunk", path: "a.txt", in: repo.root)
        #expect(owners.isEmpty, "\(owners.count) owners read")
    }

    /// Pin: an honest trailer names its chat.
    @Test func anHonestTrailerNamesItsChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try WB.scratch("owner")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        try Self.trunk(repo, trailers: ["Nucleic-Session: wb-one"], scratch: scratch)
        let owners = await NvrsionTrunk().sessionFileOwner(trunkBranch: "wb-trunk", path: "a.txt", in: repo.root)
        #expect(owners == ["wb-one"])
    }
}

// MARK: - Item 5 (AU-3): the journal's squash rollback removes `SQUASH_MSG` as an entry of the held git folder

@Suite("round 6h wiring B: the journal removes SQUASH_MSG through the held git folder", .hostGitTestTrust, .localGitTransport)
struct GitJournalSquashMessageRoundSixHWiringTests {
    /// A squash staged in the root checkout (`SQUASH_MSG` naming the source commit) and an integrate record at
    /// `.integrating`: recovery proves the squash its own and runs `reset --merge HEAD`. Right after the real reset, the
    /// stand-in puts a FOLDER named `SQUASH_MSG` (holding a file) where the message was. The journal's removal now goes
    /// through `GitWorktreeManager.removeSquashMessage(in:)` (`unlinkat` of one entry relative to the git folder opened
    /// link-free), which never removes a folder or what it holds; the folder and its file stay, and the record completes.
    /// Before: `FileManager.removeItem(atPath: <gitDir>/SQUASH_MSG)` removed by path, a folder with everything in it.
    /// Revert: GitOperationJournal.swift `reconcileIntegration`, squash arm: `GitWorktreeManager.removeSquashMessage(in:
    /// gitDir)` → `try? FileManager.default.removeItem(atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))`.
    @Test func theSquashRollbackRemovesOnlyAnEntry() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let root = repo.root
        try WB.git(["checkout", "-q", "-b", "wb-side"], in: root)
        let side = try WB.commit("s.txt", "s\n", message: "side", in: root)
        try WB.git(["checkout", "-q", "main"], in: root)
        let head = try WB.tip("HEAD", in: root)
        try WB.git(["merge", "-q", "--squash", "wb-side"], in: root)
        let identity = try #require(await GitOperationSafety.identity(of: root, git: GitRunner()))
        let gitDir = identity.gitDir
        try #require(WB.read(gitDir + "/SQUASH_MSG")?.contains(side) == true, "git wrote no SQUASH_MSG naming the source")
        // Integration 6c (class T): `*"--merge "*` without a leading space: in `… reset --merge HEAD` the one space between
        // the two words is taken by `" reset "`, so the former `*" reset "*" --merge "*` never matched and the stand-in never
        // put the folder at `SQUASH_MSG` (measured on the build Mac's /bin/sh).
        try standIn.setAction("""
            case " $* " in *" reset "*"--merge "*) '\(standIn.realGit)' "$@"; wbStatus=$?; \
            /bin/rm -f '\(gitDir)/SQUASH_MSG'; /bin/mkdir -p '\(gitDir)/SQUASH_MSG' && : > '\(gitDir)/SQUASH_MSG/kept'; \
            exit $wbStatus ;; esac
            """)
        let journal = try await GitOperationJournal.forRepository(at: root, git: standIn.runner)
        let now = Date()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion,
            operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now,
            owner: .current, commonDir: journal.commonDir,
            target: .init(checkout: identity, ref: "main", oidBefore: head, originalBranch: "main", originalHeadOID: head),
            source: .init(checkout: identity, branch: "wb-side", oid: side),
            strategy: "squash", commitMessage: "wb squash", stash: nil, resultOID: nil,
            resync: nil, phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .integrating, at: now)]))
        let settlement = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await GitOperationReconciler(git: standIn.runner).settle(lease)
        }
        try #require(!standIn.calls(with: ["reset", "--merge", "HEAD"]).isEmpty, "recovery never reset the squash")
        #expect(WB.exists(gitDir + "/SQUASH_MSG/kept"), "the removal went into a folder named SQUASH_MSG")
        #expect(try WB.git(["diff", "--cached", "--quiet"], in: root, allowFailure: true).status == 0)
        if case .completed = settlement {} else { Issue.record("expected the record to complete, got \(settlement)") }
    }
}
#endif
