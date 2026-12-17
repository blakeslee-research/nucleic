// Round 6j, writer 6j-W2 (`.orchestra-notes/h3-6j-w2.md`): the call sites, the journal, the trunk with its pre-land hook,
// the plumbing commit and the promotion's holder probe.
//
// - X6i-1: two honest large reads (the untracked half of the chat's diff view; the diagnostic report's session patch)
//   keep up to 256 MiB, as the tracked half of the diff view does.
// - Z6i-3 / T6i-4 (H3-D196): a chat branch that moved before the rebase refuses the ship with `HostGitChatBranchMoved`
//   and leaves the record to settle (rolled back, the target's set-aside changes restored).
// - Z6i-4: the rebase rollback reads the chat's tip as `refs/heads/<branch>`, never by the bare name.
// - Z6i-5 (H3-D211): a squash message over 1 MiB is "not this squash" (false), never a throw that defers for ever.
// - Z6i-2 (H3-D197): the pre-land hook's time limit takes effect, and a program that keeps the pipes open after the hook
//   ended does not hold the landing up.
// - Z6i-7: the trunk's resync ends no merge that was already there right before its own call.
// - Z6i-8: a cancellation after `rebase --quit` returns the outcome "ended, HEAD not restored".
// - P-3 (H3-D213): the holder probe reads the full symbolic ref, so a tag named like the branch does not change it.
//
// Real git in throwaway repositories (`GitTestRepo`'s folders, or `nucleic-tests-6j2-<8 hex>` scratch folders). Set-up steps
// that stand for the user's or an agent's own git use plain git through `SixJ.git`, bounded (30 s). POSIX and DEBUG only
// (task-local seams). Every suite carries `.hostGitTestTrust` and `.localGitTransport`. Each test names its revert. A hook
// test never leaves its background program running (the program's pid is recorded and the program is killed in `defer`).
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

private struct SixJFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A value a `@Sendable` seam records and the test reads (the seam must have been reached, or a pass proves nothing).
private final class SixJBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var fired = false

    func set(_ value: String) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// True exactly once: the first call.
    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

private enum SixJ {
    static let trunkBranch = "nucleic/trunk"
    static let identity = [
        "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
    ]

    /// Plain git (never the app's runner), with a fixed identity, no system or global config, no editor. Bounded: killed
    /// after 30 seconds. Returns the status and the trimmed stdout; throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    static func git(
        _ arguments: [String], in directory: String, allowFailure: Bool = false
    ) async throws -> (status: Int32, out: String) {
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
            .appendingPathComponent("nucleic-tests-6j2-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
        guard try await AsyncTestLatch.runProcess(process, within: 30) else {
            throw SixJFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixJFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    /// The synchronous twin of `git`, ONLY for the product's synchronous test hooks: a hook runs inside the product's
    /// own call, so it cannot suspend, and the git it runs there is what the test is about (an agent acting at that
    /// moment). Everywhere else use `git`, which suspends instead of holding a cooperative-pool thread.
    @discardableResult
    static func blockingGit(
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
            .appendingPathComponent("nucleic-tests-6j2-out-\(UUID().uuidString)")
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
            throw SixJFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixJFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    static func tip(_ ref: String, in directory: String) async throws -> String {
        try await git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    static func write(_ name: String, _ contents: String, in directory: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
    }

    /// Whether `MERGE_HEAD` exists for the checkout at `directory`.
    static func mergeInProgress(in directory: String) async -> Bool {
        (try? await git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: directory, allowFailure: true))?.status == 0
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// `realpath` of an existing path (macOS keeps `/private` and `/System/Volumes/Data` as `realpath` gives them).
    static func canonical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// A fresh canonical scratch folder named `nucleic-tests-6j2-<8 hex>`.
    static func scratch() throws -> String {
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6j2-\(token)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return canonical(raw)
    }

    /// A chat worktree off `main` with one committed file (`feature.txt`).
    static func chat(
        _ repo: GitTestRepo, slug: String
    ) async throws -> (manager: GitWorktreeManager, project: Project, worktree: Worktree) {
        let manager = GitWorktreeManager()
        let project = repo.project()
        let worktree = try await manager.create(for: .generate(), in: project, base: "main", slug: slug)
        try repo.write("feature.txt", "f\n", in: worktree.path)
        try await manager.finalize(worktree, commit: .auto(message: "feature"))
        return (manager, project, worktree)
    }

    /// Makes `main` move (a commit in the repository's own checkout).
    static func moveMain(_ repo: GitTestRepo) async throws {
        try repo.write("m.txt", "m\n")
        try await repo.plain(["add", "m.txt"])
        try await repo.plain(["commit", "-q", "-m", "main moved"])
    }

    /// A commit on top of `main`'s tip with the same tree, made with `commit-tree`; no ref moves.
    static func childOfMain(in root: String) async throws -> String {
        let base = try await tip("main", in: root)
        let tree = try await git(["rev-parse", "--verify", base + "^{tree}"], in: root).out
        return try await git(["commit-tree", tree, "-p", base, "-m", "x on top of the target"], in: root).out
    }

    /// A commit object with `parent`'s tree whose message is `bodyBytes` bytes long; written with `hash-object` (the object
    /// only: no ref moves).
    static func commitObject(
        parent: String, bodyBytes: Int, in directory: String, scratch: String
    ) async throws -> String {
        let tree = try await git(["rev-parse", "--verify", parent + "^{tree}"], in: directory).out
        var object = "tree \(tree)\nparent \(parent)\n"
            + "author Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
            + "committer Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
        object += "\n6j2 commit\n"
        if bodyBytes > 0 {
            let line = String(repeating: "w", count: 63) + "\n"
            object += "\n" + String(repeating: line, count: max(1, bodyBytes / 64))
        }
        let file = scratch + "/commit-object-\(UUID().uuidString.prefix(6))"
        try Data(object.utf8).write(to: URL(fileURLWithPath: file))
        return try await git(["hash-object", "-t", "commit", "-w", "--literally", file], in: directory).out
    }

    /// The journal's records of `kind` for the repository at `root`.
    static func records(kind: String, in root: String) async throws -> [GitOperationRecord] {
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        return try journal.entries().compactMap { entry in
            if case .record(let record) = entry, record.kind == kind { return record }
            return nil
        }
    }

    /// A trunk (set up, nothing landed).
    static func ensuredTrunk(_ repo: GitTestRepo) async throws -> (trunk: NvrsionTrunk, path: String) {
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        return (trunk, trunkPath)
    }

    /// A trunk with one landing (`a.txt`). Nil (after recording an issue) when the set-up's own landing failed.
    static func trunk(_ repo: GitTestRepo) async throws -> (trunk: NvrsionTrunk, path: String)? {
        let made = try await ensuredTrunk(repo)
        try repo.write("a.txt", "a\n", in: made.path)
        let landed = await made.trunk.land(trunkPath: made.path, session: .generate(), paths: ["a.txt"], message: "A")
        guard case .landed = landed else {
            Issue.record("expected a landing, got \(landed)")
            return nil
        }
        return made
    }

    /// Round 6l (RK2-6): what the test can know about the process with `pid`, by `ps -o lstart=,stat=` (macOS and Linux
    /// alike): when it started (to the second) and whether it is a zombie (exited, not yet reaped by its parent; `kill(pid,
    /// 0)` still succeeds on one). Nil when there is no such process. When `ps` cannot be run at all, the answer falls
    /// back to `kill(pid, 0)` with an empty start time (no identity check is then possible).
    static func snapshot(of pid: Int32) -> (started: String, zombie: Bool)? {
        guard pid > 1 else { return nil }
        func fallback() -> (started: String, zombie: Bool)? { kill(pid, 0) == 0 ? ("", false) : nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ps", "-o", "lstart=", "-o", "stat=", "-p", String(pid)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return fallback() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus == 126 || process.terminationStatus == 127 { return fallback() }
        let tokens = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard tokens.count >= 2, let state = tokens.last else { return nil }
        return (tokens.dropLast().joined(separator: " "), state.hasPrefix("Z"))
    }

    /// Round 6l (RK2-6): a program a hook recorded the pid of in `pidFile`, known by its pid AND its start time, read ONCE
    /// right after the pid was recorded (a poller reads the file every 25 ms until the pid is there). Every later
    /// question and every signal checks that the process with that pid is still the one the test saw: after the program
    /// ended and was reaped, a reused pid has another start time (or is another process), and nothing is signalled. A
    /// zombie counts as gone. Only a pid this test's own hook wrote is ever signalled, and only by `SIGKILL` through
    /// `killIfStillTheSame`.
    final class Recorded: @unchecked Sendable {
        let pidFile: String
        private let lock = NSLock()
        private var identity: (pid: Int32, started: String)?
        private var group: Bool?
        private var stopped = false
        private var attempts = 0

        init(_ pidFile: String) {
            self.pidFile = pidFile
            poll()
        }

        private func poll() {
            lock.lock()
            let done = identity != nil || stopped || attempts >= 2_400
            attempts += 1
            lock.unlock()
            if done { return }
            if !capture() {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.025) { [self] in poll() }
            }
        }

        /// Reads the pid file and, when it holds a pid, remembers the process's identity (the first time only).
        @discardableResult
        private func capture() -> Bool {
            guard let pid = SixJ.recordedPid(pidFile), let seen = SixJ.snapshot(of: pid), !seen.zombie else { return false }
            let leads = getpgid(pid) == pid
            lock.lock()
            defer { lock.unlock() }
            if identity == nil {
                identity = (pid, seen.started)
                group = leads
            }
            return true
        }

        /// Whether, when the pid was seen, the program led its own process group (`getpgid(pid) == pid`); nil when it was
        /// never seen.
        var leadsOwnGroup: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return group
        }

        private func known() -> (pid: Int32, started: String)? {
            lock.lock()
            let current = identity
            lock.unlock()
            if current != nil { return current }
            capture()
            lock.lock()
            defer { lock.unlock() }
            return identity
        }

        /// Whether the program the test saw is still running: the same pid with the same start time, not a zombie.
        func isRunning() -> Bool {
            guard let seen = known(), let now = SixJ.snapshot(of: seen.pid) else { return false }
            return now.started == seen.started && !now.zombie
        }

        /// `SIGKILL` to the program, only when it is still the one the test saw. True when a signal was sent.
        @discardableResult
        func killIfStillTheSame() -> Bool {
            guard let seen = known(), seen.pid > 1, isRunning() else { return false }
            return kill(seen.pid, SIGKILL) == 0
        }

    }

    /// The pid a hook recorded in `pidFile`, nil when it recorded none (the hook did not run).
    static func recordedPid(_ pidFile: String) -> Int32? {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
        else { return nil }
        return pid
    }

    /// Round 6k (RJ2-6): the backstop of a test that starts a hook. After `seconds` it kills the recorded programs that
    /// still run and records THAT IT HAD TO: `fired` is then true. A test reads `fired` after the call under test returned:
    /// false means the product ended the hook itself (or left it alone, as the test expects), so a pass is a pass by value
    /// and not merely "the test finished before its time limit". `cancel()` (in `defer`) stops it; the item runs on a
    /// global queue, `seconds` stays under the test's own time limit (1 minute). Round 6l (RK2-6): it signals a program
    /// only while it is still the process the test saw (`Recorded.killIfStillTheSame`).
    final class Watchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var item: DispatchWorkItem?
        private var killed = false

        init(_ programs: [Recorded], after seconds: TimeInterval = 30) {
            let work = DispatchWorkItem { [self] in
                for program in programs where program.killIfStillTheSame() {
                    lock.lock()
                    killed = true
                    lock.unlock()
                }
            }
            item = work
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: work)
        }

        /// True when the watchdog found the recorded program still running and killed it.
        var fired: Bool {
            lock.lock()
            defer { lock.unlock() }
            return killed
        }

        func cancel() {
            lock.lock()
            let work = item
            item = nil
            lock.unlock()
            work?.cancel()
        }
    }

    /// An integration record the way the app writes one, for `GitOperationReconciler.landed`.
    static func squashRecord(common: String, place: String, before: String) -> GitOperationRecord {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let checkout = GitOperationSafety.CheckoutIdentity(worktreePath: place, gitDir: "", commonDir: common)
        return GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now, owner: .current, commonDir: common,
            target: .init(checkout: checkout, ref: "main", oidBefore: before, originalBranch: nil, originalHeadOID: nil),
            source: .init(checkout: checkout, branch: "feature", oid: before),
            strategy: "squash", commitMessage: "the squash message", stash: nil, resultOID: nil, resync: nil,
            phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil, history: [])
    }
}

// MARK: - X6i-1: honest large reads

// MARK: - Z6i-3, Z6i-4, Z6i-5: the rebase arm's refusal, the rollback's read, the squash message

@Suite("round 6j: a ship refused before the rebase settles; by-name reads and huge messages", .hostGitTestTrust, .localGitTransport)
struct HostGitShipSettlementRoundSixJTests {
    /// Z6i-3 / T6i-4 (H3-D196): the target holds the user's uncommitted work; the chat's branch is moved right after the
    /// pre-rebase HEAD check, so the ship is refused before the rebase (`HostGitChatBranchMoved`: nothing ran). The record
    /// is settled as rolled back: the user's work is back in the target, no stash and no recovery ref is left, no record
    /// blocks the next ship, and with the chat's branch back where it was, a second ship lands.
    /// Before: the record was an attention record, the stash stayed set aside, and every ship into the target was blocked.
    /// Revert (row j-rebase-norecord): WorktreeManager.swift `integrate`, `.rebase` arm: the body of `guard
    /// HostPathBytes.same(chatNow, sourceOID) else { … }` → the old `try? lease.update { $0.attention = .init(reason:
    /// HostGitUnexpectedHead.attentionReason, phase: $0.phase); $0.phase = .needsAttention }` then the throw of a
    /// `HostGitUnexpectedHead` (the test fails on the error type, the stash and the record).
    @Test func aRefusalBeforeTheRebaseGivesTheStashBack() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixJ.chat(repo, slug: "six-j-stash")
        try await SixJ.moveMain(repo)
        let root = repo.root
        let moved = try await SixJ.childOfMain(in: root)
        let chatRef = "refs/heads/" + wt.branch
        let original = try await SixJ.tip(chatRef, in: root)
        let mainBefore = try await SixJ.tip("main", in: root)
        let dirt = "# test repo\nlocal wip\n"
        try repo.write("README.md", dirt)

        let movedBox = SixJBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.rebase", movedBox.first() else { return }
            let ok = (try? SixJ.blockingGit(["update-ref", chatRef, moved], in: root)) != nil
            movedBox.set(ok ? "yes" : "")
        }
        var refusal: HostGitChatBranchMoved?
        do {
            _ = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
                try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
            }
        } catch let error as HostGitChatBranchMoved {
            refusal = error
        } catch {
            Issue.record("expected the chat-branch-moved refusal, got \(error)")
        }
        try #require(movedBox.value == "yes", "the chat's branch was never moved")
        #expect(refusal != nil, "the ship was not refused")
        #expect(try await SixJ.tip("main", in: root) == mainBefore, "the target moved")
        #expect(repo.read("README.md") == dirt, "the user's work was not given back")
        #expect(try await SixJ.git(["stash", "list"], in: root).out.isEmpty, "a stash is still set aside")
        #expect(
            try await SixJ.git(["for-each-ref", "--format=%(refname)", "refs/nucleic-recovery/"], in: root).out.isEmpty,
            "a recovery ref is left")
        let records = try await SixJ.records(kind: GitOperationRecord.integrateKind, in: root)
        #expect(records.isEmpty, "a record is left: \(records.map(\.phase))")

        // Not blocked: with the chat's branch back where the ship read it, the next ship lands.
        try await SixJ.git(["update-ref", chatRef, original, moved], in: root)
        let second = try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        guard case .clean = second else {
            Issue.record("expected the second ship to land, got \(second)")
            return
        }
    }

    /// Z6i-4: the rebase rollback proves "the source branch returned to its journaled tip" by `refs/heads/<branch>`. A
    /// rebase of the chat is in progress in its worktree (the journaled source commit is its `orig-head`); right after the
    /// `rebase --abort` the chat's branch is moved elsewhere and a TAG named like the branch is put at the journaled commit.
    /// The record is not settled as a rollback: it is an attention record ("the source branch did not return to its
    /// journaled tip").
    /// Before: the bare name was read, git resolved the tag first, the check passed and the record was rolled back.
    /// Revert (row j-rollback-tag): GitOperationJournal.swift `reconcileIntegration`: `"refs/heads/\(record.source.branch)^{commit}"`
    /// → `"\(record.source.branch)^{commit}"` (and the `outputLimit` may stay).
    @Test func aTagNamedLikeTheChatBranchDoesNotSettleARollback() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let branch = "six-j-chat"
        let chatPath = repo.container + "/six-j-chat"
        try await SixJ.git(["worktree", "add", "-q", "-b", branch, chatPath], in: root)
        try SixJ.write("README.md", "chat\n", in: chatPath)
        try await SixJ.git(["commit", "-q", "-am", "chat edit"], in: chatPath)
        let source = try await SixJ.tip("refs/heads/" + branch, in: root)
        try SixJ.write("README.md", "main\n", in: root)
        try await SixJ.git(["commit", "-q", "-am", "main edit"], in: root)
        let before = try await SixJ.tip("main", in: root)
        let stopped = try await SixJ.git(["rebase", "main"], in: chatPath, allowFailure: true)
        try #require(stopped.status != 0, "the rebase did not stop on its conflict")

        let target = try #require(await GitOperationSafety.identity(of: root, git: GitRunner()))
        let chat = try #require(await GitOperationSafety.identity(of: chatPath, git: GitRunner()))
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        let now = Date()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion,
            operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now,
            owner: .current, commonDir: journal.commonDir,
            target: .init(checkout: target, ref: "main", oidBefore: before, originalBranch: "main", originalHeadOID: before),
            source: .init(checkout: chat, branch: branch, oid: source),
            strategy: "rebase", commitMessage: "six-j rebase", stash: nil, resultOID: nil,
            resync: nil, phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .integrating, at: now)]))

        let sawAbort = SixJBox(), moved = SixJBox()
        let hook: @Sendable (String) -> Void = { verb in
            if verb == "rebase" { sawAbort.set("yes"); return }
            guard sawAbort.value == "yes", verb == "rev-parse", moved.first() else { return }
            let tagged = (try? SixJ.blockingGit(["tag", branch, source], in: root)) != nil
            let elsewhere = (try? SixJ.blockingGit(["update-ref", "refs/heads/" + branch, before, source], in: root)) != nil
            moved.set(tagged && elsewhere ? "yes" : "")
        }
        let settlement = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
                try await GitOperationReconciler(git: GitRunner()).settle(lease)
            }
        }
        try #require(sawAbort.value == "yes", "no rebase was aborted")
        try #require(moved.value == "yes", "the branch and the tag were never set")
        guard case .needsAttention(let record) = settlement else {
            Issue.record("expected an attention record, got \(settlement)")
            return
        }
        #expect(record.phase == .needsAttention)
    }

}

// MARK: - Z6i-2: the pre-land hook

// MARK: - Z6i-7: the trunk's resync

// MARK: - Z6i-8: End Rebase and a cancellation

// MARK: - P-3: the promotion's holder probe

#endif
