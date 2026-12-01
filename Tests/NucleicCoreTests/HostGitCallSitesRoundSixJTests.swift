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

    static func tip(_ ref: String, in directory: String) throws -> String {
        try git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    static func write(_ name: String, _ contents: String, in directory: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
    }

    /// Whether `MERGE_HEAD` exists for the checkout at `directory`.
    static func mergeInProgress(in directory: String) -> Bool {
        (try? git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: directory, allowFailure: true))?.status == 0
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

    /// A text file of `mebibytes` MiB: lines of 64 bytes (`63 × a` and a line feed), written in 1 MiB pieces.
    static func writeLargeFile(_ path: String, mebibytes: Int) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let line = String(repeating: "a", count: 63) + "\n"
        let piece = Data(String(repeating: line, count: (1 << 20) / 64).utf8)
        for _ in 0..<mebibytes { try handle.write(contentsOf: piece) }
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
    static func childOfMain(in root: String) throws -> String {
        let base = try tip("main", in: root)
        let tree = try git(["rev-parse", "--verify", base + "^{tree}"], in: root).out
        return try git(["commit-tree", tree, "-p", base, "-m", "x on top of the target"], in: root).out
    }

    /// A commit object with `parent`'s tree whose message is `bodyBytes` bytes long; written with `hash-object` (the object
    /// only: no ref moves).
    static func commitObject(
        parent: String, bodyBytes: Int, in directory: String, scratch: String
    ) throws -> String {
        let tree = try git(["rev-parse", "--verify", parent + "^{tree}"], in: directory).out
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
        return try git(["hash-object", "-t", "commit", "-w", "--literally", file], in: directory).out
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

        /// Ends the poller (in `defer`).
        func stopWatching() {
            lock.lock()
            stopped = true
            lock.unlock()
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

        /// True once the program is gone (checked every 50 ms), false when it still runs after `seconds`.
        func waitUntilGone(upTo seconds: TimeInterval) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while isRunning() {
                if Date() >= end { return false }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return true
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

@Suite("round 6j: a large honest diff is read whole", .hostGitTestTrust, .localGitTransport)
struct HostGitLargeDiffRoundSixJTests {
    /// X6i-1: the chat's diff view reads its untracked files too: one untracked text file of 65 MiB (more than the runner's
    /// 64 MiB default) is shown whole, with its name in the patch.
    /// Before (round 6i): the `diff --no-index` read took the 64 MiB default and the whole view failed with `outputTooLarge`.
    /// Revert (row j-diff-untracked): WorktreeManager.swift `diff(of:_:)`: `, outputLimit: 256 << 20` removed from the
    /// `["diff", "--no-index", "--", "/dev/null", path]` read.
    @Test func anUntrackedFileOver64MiBStillShowsInTheDiff() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let worktree = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-j-big")
        try SixJ.writeLargeFile(worktree.path + "/big.txt", mebibytes: 65)
        let diff = try await manager.diff(of: worktree)
        #expect(diff.files.contains { $0.path == "big.txt" && $0.status == .untracked }, "files: \(diff.files.map(\.path))")
        #expect(diff.patch.contains("big.txt"))
        #expect(diff.patch.utf8.count > 64 << 20, "the patch is only \(diff.patch.utf8.count) bytes")
    }

    /// X6i-1: the diagnostic report's whole patch (`sessionDiff`) is a total over every batch of its read: a 65 MiB file
    /// the chat landed on the trunk is read whole.
    /// Before (round 6i): the total was bounded at the 64 MiB default and the report threw `outputTooLarge`.
    /// Revert (row j-sessiondiff): NvrsionTrunk.swift `sessionDiff`: `, outputLimit: 256 << 20` removed from the
    /// `checkedSpliced(["diff", "--no-renames", …])` read.
    @Test func aSessionDiffOver64MiBIsRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let made = try await SixJ.ensuredTrunk(repo)
        let session = SessionID.generate()
        try SixJ.writeLargeFile(made.path + "/big.txt", mebibytes: 65)
        let landed = await made.trunk.land(trunkPath: made.path, session: session, paths: ["big.txt"], message: "big")
        guard case .landed = landed else {
            Issue.record("expected the landing, got \(landed)")
            return
        }
        let diff = try await made.trunk.sessionDiff(
            root: repo.root, trunkBranch: SixJ.trunkBranch, base: "main", session: session)
        #expect(diff.files.map(\.path) == ["big.txt"])
        #expect(diff.patch.contains("big.txt"))
        #expect(diff.patch.utf8.count > 64 << 20, "the patch is only \(diff.patch.utf8.count) bytes")
    }
}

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
        let moved = try SixJ.childOfMain(in: root)
        let chatRef = "refs/heads/" + wt.branch
        let original = try SixJ.tip(chatRef, in: root)
        let mainBefore = try SixJ.tip("main", in: root)
        let dirt = "# test repo\nlocal wip\n"
        try repo.write("README.md", dirt)

        let movedBox = SixJBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.rebase", movedBox.first() else { return }
            let ok = (try? SixJ.git(["update-ref", chatRef, moved], in: root)) != nil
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
        #expect(try SixJ.tip("main", in: root) == mainBefore, "the target moved")
        #expect(repo.read("README.md") == dirt, "the user's work was not given back")
        #expect(try SixJ.git(["stash", "list"], in: root).out.isEmpty, "a stash is still set aside")
        #expect(
            try SixJ.git(["for-each-ref", "--format=%(refname)", "refs/nucleic-recovery/"], in: root).out.isEmpty,
            "a recovery ref is left")
        let records = try await SixJ.records(kind: GitOperationRecord.integrateKind, in: root)
        #expect(records.isEmpty, "a record is left: \(records.map(\.phase))")

        // Not blocked: with the chat's branch back where the ship read it, the next ship lands.
        try SixJ.git(["update-ref", chatRef, original, moved], in: root)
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
        try SixJ.git(["worktree", "add", "-q", "-b", branch, chatPath], in: root)
        try SixJ.write("README.md", "chat\n", in: chatPath)
        try SixJ.git(["commit", "-q", "-am", "chat edit"], in: chatPath)
        let source = try SixJ.tip("refs/heads/" + branch, in: root)
        try SixJ.write("README.md", "main\n", in: root)
        try SixJ.git(["commit", "-q", "-am", "main edit"], in: root)
        let before = try SixJ.tip("main", in: root)
        let stopped = try SixJ.git(["rebase", "main"], in: chatPath, allowFailure: true)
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
            let tagged = (try? SixJ.git(["tag", branch, source], in: root)) != nil
            let elsewhere = (try? SixJ.git(["update-ref", "refs/heads/" + branch, before, source], in: root)) != nil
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

    /// Z6i-5 (H3-D211): an agent made the target's tip a commit whose only parent is `oidBefore` and whose message is
    /// 2 MiB. `landed` answers "not this squash" (false) instead of throwing `outputTooLarge` (a throw defers the record
    /// for ever).
    /// Before: the read threw, the settlement deferred the record, and it was "retried on the next ship" every time.
    /// Revert (row j-landed-huge): GitOperationJournal.swift `landed`, squash arm: the `do { … } catch
    /// HostGitRefusal.outputTooLarge { return false }` → `let message = try await git.checked(["log", "-1", "--format=%B",
    /// "--end-of-options", head], in: cwd, outputLimit: 1 << 20)` (the call throws and the test FAILS).
    @Test func aHugeAgentMessageIsNotThisSquash() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let root = repo.root
        let parent = try SixJ.tip("refs/heads/main", in: root)
        let huge = try SixJ.commitObject(parent: parent, bodyBytes: 2 << 20, in: root, scratch: scratch)
        let record = SixJ.squashRecord(common: root + "/.git", place: root, before: parent)
        let reconciler = GitOperationReconciler(git: GitRunner())
        #expect(try await reconciler.landed(record, head: huge, in: root) == false)
    }
}

// MARK: - Z6i-2: the pre-land hook

@Suite("round 6j: a pre-land hook's time limit takes effect", .hostGitTestTrust, .localGitTransport)
struct HostGitPreLandHookRoundSixJTests {
    /// Lands `file` in `made`'s trunk through `hook` with the three limits of this round set (the time limit, the
    /// kill grace, the drain grace), in seconds.
    private func land(
        _ file: String, hook: String, in made: (trunk: NvrsionTrunk, path: String),
        limit: TimeInterval, killGrace: TimeInterval, drainGrace: TimeInterval
    ) async -> NvrLandResult {
        await NvrsionTrunk.$testPrelandTimeout.withValue(limit) {
            await NvrsionTrunk.$testPrelandKillGrace.withValue(killGrace) {
                await NvrsionTrunk.$testPrelandDrainGrace.withValue(drainGrace) {
                    await made.trunk.land(
                        trunkPath: made.path, session: .generate(), paths: [file], message: "h", prelandHook: hook)
                }
            }
        }
    }

    /// Z6i-2 / RJ2-1 (H3-D197, H3-D217): a hook that prints nothing and runs for 300 s is rejected as timed out at the
    /// (lowered) limit AND IS GONE when the land returns: the hook is sent SIGTERM at the limit, before the drains are
    /// awaited, so its pipes close and the drains end. The drain grace is set far above the test's time limit, so only
    /// the termination can end the drains in time.
    /// Proof by value, not by elapsed time: (a) the text says "timed out", which only the time-out outcome writes (a
    /// hook that ended another way gives its own output or "pre-land check failed"); (b) the recorded program is no
    /// longer running right after the land returned; (c) the watchdog (30 s, which SIGKILLs the recorded program and
    /// records that it had to) did NOT fire: the product's own SIGTERM ended the hook, not the test's backstop. Round 6j's
    /// race was a task group, which returned only after the hook ended by itself, so there the backstop fired.
    /// Before 6j: the drains were awaited first (until the hook ended, 300 s) and `terminate()` came after them.
    /// Revert (row k-hook-race): NvrsionTrunk.swift `runPrelandHook`: `latch.wait(upTo: timeoutSeconds)` →
    /// `latch.wait(upTo: .greatestFiniteMagnitude)` → the land returns only after the watchdog killed the hook at 30 s,
    /// with the hook's own failure text (no "timed out") and `fired` true: the test FAILS by value, nothing is left
    /// running (the watchdog and the `defer` killed it). The test's own time limit (1 minute) is only a backstop.
    @Test(.timeLimit(.minutes(1)))
    func aSilentSlowHookTimesOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        let pidFile = scratch + "/pid"
        let shell = SixJ.Recorded(pidFile)
        defer {
            shell.stopWatching()
            shell.killIfStillTheSame()
            try? FileManager.default.removeItem(atPath: scratch)
        }
        let made = try await SixJ.ensuredTrunk(repo)
        try repo.write("h.txt", "h\n", in: made.path)
        let hook = "echo $$ > '\(pidFile)'; exec sleep 300"
        let dog = SixJ.Watchdog([shell], after: 30)
        defer { dog.cancel() }
        let result = await land("h.txt", hook: hook, in: made, limit: 1, killGrace: 2, drainGrace: 600)
        let stillRunning = shell.isRunning()
        try #require(SixJ.recordedPid(pidFile) != nil, "the hook never recorded its pid: it did not start")
        guard case .rejected(let text) = result else {
            Issue.record("expected .rejected, got \(result)")
            return
        }
        #expect(text.contains("timed out"), "the text: \(text)")
        #expect(!stillRunning, "the hook was still running when the land returned")
        #expect(!dog.fired, "the product did not end the hook: the test's watchdog had to kill it")
    }

    /// RJ2-1 (H3-D217): a hook that ignores SIGTERM (`trap '' TERM`; an ignored signal survives the `exec`) is ended by
    /// the SIGKILL that follows the kill grace (2 s here): the land returns as timed out and the recorded program is
    /// gone. The drain grace (1 s) is the only thing that could end the land without the kill, and it leaves the program
    /// running: that is what the test tells apart. By value: "timed out", the recorded program not running when the
    /// land returned, the watchdog not fired.
    /// Revert (row k-hook-kill): NvrsionTrunk.swift `runPrelandHook`: the line `Self.signalHook(pid:
    /// process.processIdentifier, SIGKILL)` removed → the drains end after their grace with `sleep` still running →
    /// `isRunning` is true and the test FAILS by value; the `defer` (and the watchdog) kill it. Round 6l (RK2-6, class T):
    /// the recorded program is signalled by the `defer` and the watchdog only while it is still the process the test saw
    /// (same pid, same start time, not a zombie), so a pid reused after the product reaped the hook is never touched.
    @Test(.timeLimit(.minutes(1)))
    func aHookThatIgnoresTermIsKilled() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        let pidFile = scratch + "/pid"
        let shell = SixJ.Recorded(pidFile)
        defer {
            shell.stopWatching()
            shell.killIfStillTheSame()
            try? FileManager.default.removeItem(atPath: scratch)
        }
        let made = try await SixJ.ensuredTrunk(repo)
        try repo.write("t.txt", "t\n", in: made.path)
        let hook = "trap '' TERM; echo $$ > '\(pidFile)'; exec sleep 300"
        let dog = SixJ.Watchdog([shell], after: 30)
        defer { dog.cancel() }
        let result = await land("t.txt", hook: hook, in: made, limit: 1, killGrace: 2, drainGrace: 1)
        let stillRunning = shell.isRunning()
        try #require(SixJ.recordedPid(pidFile) != nil, "the hook never recorded its pid: it did not start")
        guard case .rejected(let text) = result else {
            Issue.record("expected .rejected, got \(result)")
            return
        }
        #expect(text.contains("timed out"), "the text: \(text)")
        #expect(!stillRunning, "a hook that ignores SIGTERM was still running when the land returned")
        #expect(!dog.fired, "the product did not end the hook: the test's watchdog had to kill it")
    }

    /// Z6i-2 (H3-D197): a hook that starts a background program (which keeps the hook's pipes open) and exits 0 lets the
    /// edit land: the drains stop at the grace deadline (1 s here) instead of waiting for the program (300 s).
    /// Before: the drains were awaited to the end of the stream, which came when the background program ended.
    /// Round 6k (RJ2-6, class T: restated with a watchdog): the program the hook started is recorded and is the only
    /// thing the test starts besides the hook's shell (which exits at once); a watchdog (30 s) kills it and records that
    /// it had to, and the `defer` kills it on every path. By value: `.landed`, the background program STILL running when
    /// the land returned (the land did not wait for it), and the watchdog not fired.
    /// Revert (row j-hook-child, restated): NvrsionTrunk.swift `runPrelandHook`: the `stop.set()` after the grace sleep in
    /// the `deadline` task removed → the drains end only when the watchdog kills the program (30 s): the program is not
    /// running when the land returns and `fired` is true → the test FAILS by value (not by its time limit); nothing is
    /// left running.
    @Test(.timeLimit(.minutes(1)))
    func aHookWhoseChildKeepsTheStreamReturns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        let pidFile = scratch + "/pid"
        let child = SixJ.Recorded(pidFile)
        defer {
            child.stopWatching()
            child.killIfStillTheSame()
            try? FileManager.default.removeItem(atPath: scratch)
        }
        let made = try await SixJ.ensuredTrunk(repo)
        try repo.write("c.txt", "c\n", in: made.path)
        let hook = "sleep 300 & echo $! > '\(pidFile)'; exit 0"
        let dog = SixJ.Watchdog([child], after: 30)
        defer { dog.cancel() }
        let result = await land(
            "c.txt", hook: hook, in: made, limit: NvrsionTrunk.prelandTimeoutSeconds, killGrace: 2, drainGrace: 1)
        // The set-up held: the background program the hook started is still running (it kept the pipes open).
        let stillRunning = child.isRunning()
        try #require(SixJ.recordedPid(pidFile) != nil, "the hook never recorded its pid: it did not start")
        guard case .landed = result else {
            Issue.record("expected .landed, got \(result)")
            return
        }
        #expect(stillRunning, "the hook's background program was not running")
        #expect(!dog.fired, "the land waited for the background program: the test's watchdog had to kill it")
    }

    /// Round 6l (RK2-4; measured: Foundation's `Process` makes the hook the leader of its own process group on macOS): a
    /// hook whose shell does NOT `exec` and waits for a child (`sleep 300 & echo $! > child; wait`) is rejected as timed
    /// out and BOTH the shell and its child are gone when the land returns: the time-out's signals go to the hook's
    /// process group, not to the shell's pid alone (round 6k left the child running and holding the pipes, able to write
    /// into the trunk after the time-out was reported). The shell's and the child's pids are recorded by the hook; each is
    /// known by pid and start time (`SixJ.Recorded`), the watchdog (30 s) kills whatever still runs and records that it
    /// had to, and the `defer`s end both on every path (only while each is still the process seen). By value: "timed
    /// out"; the shell not running at once; the child not running (polled for up to 3 s: its exit is reaped by the system's
    /// init, not by the test's process); the watchdog not fired. On macOS the test also requires that the shell led its own
    /// group when its pid was seen. Where it does not (a platform whose `Process` leaves the hook in the app's group, which
    /// is not settled by reading), the product signals the pid alone, as before; there the child is expected to survive
    /// and the `defer` ends it, and the test checks the shell only.
    /// Revert (row l-hook-group): NvrsionTrunk.swift `signalHook(pid:_:)`: `kill(-pid, signal)` → `kill(pid, signal)` →
    /// the shell dies and the child keeps running (and keeps the pipes: the drains end at their 1 s grace) → the child
    /// still runs after 3 s and the test FAILS by value (macOS); the `defer` kills the child.
    @Test(.timeLimit(.minutes(1)))
    func aHookWithAForegroundChildIsEndedWithItsWholeGroup() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        let shell = SixJ.Recorded(scratch + "/pid")
        let child = SixJ.Recorded(scratch + "/child")
        defer {
            shell.stopWatching()
            child.stopWatching()
            shell.killIfStillTheSame()
            child.killIfStillTheSame()
            try? FileManager.default.removeItem(atPath: scratch)
        }
        let made = try await SixJ.ensuredTrunk(repo)
        try repo.write("g.txt", "g\n", in: made.path)
        let hook = "echo $$ > '\(shell.pidFile)'; sleep 300 & echo $! > '\(child.pidFile)'; wait"
        let dog = SixJ.Watchdog([shell, child], after: 30)
        defer { dog.cancel() }
        let result = await land("g.txt", hook: hook, in: made, limit: 1, killGrace: 2, drainGrace: 1)
        let shellRunning = shell.isRunning()
        let childGone = await child.waitUntilGone(upTo: 3)
        try #require(SixJ.recordedPid(shell.pidFile) != nil, "the hook never recorded its pid: it did not start")
        try #require(SixJ.recordedPid(child.pidFile) != nil, "the hook never started its child")
        guard case .rejected(let text) = result else {
            Issue.record("expected .rejected, got \(result)")
            return
        }
        #expect(text.contains("timed out"), "the text: \(text)")
        #expect(!shellRunning, "the hook's shell was still running when the land returned")
        #if canImport(Darwin)
        #expect(shell.leadsOwnGroup == true, "the hook did not lead its own process group")
        #endif
        if shell.leadsOwnGroup == true {
            #expect(childGone, "the hook's child was still running after the time-out: only the shell was signalled")
        }
        #expect(!dog.fired, "the product did not end the hook: the test's watchdog had to kill it")
    }

    /// Round 6l (RK2-5): a hook that handles SIGTERM (`trap 'echo t > marker; exit 3' TERM`) gets its handler run: the
    /// time-out's first signal is SIGTERM, and the kill grace (20 s here) is far longer than the hook needs. By value: the
    /// marker file exists with the handler's text, the text says "timed out", the hook's shell is not running, and the
    /// watchdog (30 s) did not fire. Without the SIGTERM step nothing stops the hook before the kill grace ends, and
    /// SIGKILL runs no handler: no marker. (The other time-out tests cannot tell: SIGKILL ends their hooks anyway.)
    /// Revert (row l-hook-term): NvrsionTrunk.swift `runPrelandHook`: the line `if !latch.hasExited, process.isRunning {
    /// Self.signalHook(pid: process.processIdentifier, SIGTERM) }` deleted → the land returns after the kill grace (about
    /// 21 s, under the 30 s watchdog) with no marker → the test FAILS by value; the SIGKILL of the kill step (and the
    /// `defer`) leave nothing running.
    @Test(.timeLimit(.minutes(1)))
    func aHookThatTrapsTermRunsItsHandler() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixJ.scratch()
        let shell = SixJ.Recorded(scratch + "/pid")
        let marker = scratch + "/marker"
        defer {
            shell.stopWatching()
            shell.killIfStillTheSame()
            try? FileManager.default.removeItem(atPath: scratch)
        }
        let made = try await SixJ.ensuredTrunk(repo)
        try repo.write("m.txt", "m\n", in: made.path)
        let hook = "trap \"echo t > '\(marker)'; exit 3\" TERM; echo $$ > '\(shell.pidFile)'; while :; do sleep 1; done"
        let dog = SixJ.Watchdog([shell], after: 30)
        defer { dog.cancel() }
        let result = await land("m.txt", hook: hook, in: made, limit: 1, killGrace: 20, drainGrace: 1)
        let shellRunning = shell.isRunning()
        let written = try? String(contentsOfFile: marker, encoding: .utf8)
        try #require(SixJ.recordedPid(shell.pidFile) != nil, "the hook never recorded its pid: it did not start")
        guard case .rejected(let text) = result else {
            Issue.record("expected .rejected, got \(result)")
            return
        }
        #expect(text.contains("timed out"), "the text: \(text)")
        #expect(written?.trimmingCharacters(in: .whitespacesAndNewlines) == "t", "the hook's TERM handler did not run")
        #expect(!shellRunning, "the hook's shell was still running when the land returned")
        #expect(!dog.fired, "the product did not end the hook: the test's watchdog had to kill it")
    }
}

// MARK: - Z6i-7: the trunk's resync

@Suite("round 6j: the trunk's resync ends no merge it did not start", .hostGitTestTrust, .localGitTransport)
struct HostGitTrunkResyncRoundSixJTests {
    /// Z6i-7: an agent starts a merge of its own in the trunk after the resync's first look (the seam) and before its own
    /// merge. The resync's merge is refused by git (a merge is in progress); the failure path must not end a merge that was
    /// already there right before the call: the agent's `MERGE_HEAD` is still there, and the promotion itself stands.
    /// Before: the failure path ended ANY merge present afterwards (`reset --merge`), the agent's included.
    /// Revert (row j-trunk-agentmerge; since round 6k the condition is `mayEndMerge(after:)`): NvrsionTrunk.swift
    /// `resyncTrunk`: `Self.mayEndMerge(after: lookBefore), ` removed from the failure arm's `if` → the agent's merge is
    /// ended and the test FAILS on the last expectation.
    @Test func aTrunkResyncNeverEndsAMergeItDidNotStart() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        guard let made = try await SixJ.trunk(repo) else { return }
        let root = repo.root
        // A commit the trunk does not hold (the tree of `main`, a parent of `main`'s tip): a real merge for the trunk.
        let mainTip = try SixJ.tip("refs/heads/main", in: root)
        let tree = try SixJ.git(["rev-parse", "--verify", mainTip + "^{tree}"], in: root).out
        let side = try SixJ.git(["commit-tree", tree, "-p", mainTip, "-m", "agent side"], in: root).out
        let started = SixJBox()
        let hook: @Sendable (String) -> Void = { trunkPath in
            guard started.first() else { return }
            _ = try? SixJ.git(["merge", "--no-commit", "--no-ff", side], in: trunkPath, allowFailure: true)
            started.set(SixJ.mergeInProgress(in: trunkPath) ? "yes" : "")
        }
        let result = await NvrsionTrunk.$testAfterResyncLook.withValue(hook) {
            await made.trunk.promote(
                root: root, trunkPath: made.path, trunkBranch: SixJ.trunkBranch, base: "main", message: "p")
        }
        guard case .promoted = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        try #require(started.value == "yes", "the agent's merge was never started in the trunk")
        #expect(SixJ.mergeInProgress(in: made.path), "the agent's merge was ended by the resync")
    }

    /// RJ2-3 (H3-D225), pure: the resync ends a merge it finds after its own failed merge only when the look made right
    /// before that merge was KNOWN clean: identity read, no "MERGE_HEAD unreadable" blocker, no `MERGE_HEAD`. A look
    /// that could not be made (no identity: git could not even say where the checkout is) or could not read `MERGE_HEAD`
    /// (a FIFO, a link or a huge file there) says nothing about a merge already in place.
    /// Revert (row k-resync-look): NvrsionTrunk.swift `mayEndMerge(after:)`: the body reduced to `look.mergeHead == nil`
    /// → the first two rows (no identity; the unreadable blocker) answer true and the test FAILS.
    @Test func theResyncEndsAMergeOnlyAfterAKnownCleanLook() {
        let checkout = GitOperationSafety.CheckoutIdentity(worktreePath: "/w", gitDir: "/w/.git", commonDir: "/w/.git")
        func look(
            identity: GitOperationSafety.CheckoutIdentity?, blockers: [GitOperationSafety.Blocker] = [],
            mergeHead: String? = nil
        ) -> GitOperationSafety.Probe {
            GitOperationSafety.Probe(
                identity: identity, blockers: blockers, headOID: nil, headBranch: nil, isClean: false,
                indexLocked: false, mergeHead: mergeHead)
        }
        #expect(!NvrsionTrunk.mayEndMerge(after: look(identity: nil, blockers: [.unreadable("git rev-parse failed")])),
                "a look without an identity says nothing about a merge")
        #expect(!NvrsionTrunk.mayEndMerge(after: look(identity: checkout, blockers: [GitOperationSafety.mergeHeadUnreadable])),
                "a look that could not read MERGE_HEAD says nothing about a merge")
        #expect(!NvrsionTrunk.mayEndMerge(after: look(identity: checkout, mergeHead: String(repeating: "a", count: 40))),
                "a merge already there is not the resync's")
        #expect(NvrsionTrunk.mayEndMerge(after: look(identity: checkout)), "a known clean look lets the resync end its own merge")
    }
}

// MARK: - Z6i-8: End Rebase and a cancellation

/// A repository `Q/r` on `main` inside an agent-writable root `Q` (`<scratch>/q`) whose chat worktree's `rebase main`
/// stopped on a conflict in `a.txt`.
private struct SixJRebaseFixture {
    let scratch: String
    let root: String
    let work: String
    let chat: String

    var common: String { work + "/.git" }
    var admin: String { common + "/worktrees/chat" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }

    init() throws {
        scratch = try SixJ.scratch()
        root = scratch + "/q"
        work = root + "/r"
        chat = work + "/.nucleic/worktrees/chat"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try SixJ.git(["init", "-q", "-b", "main", work], in: work)
            try SixJ.git(["config", "user.name", "Nucleic Test"], in: work)
            try SixJ.git(["config", "user.email", "test@nucleic.invalid"], in: work)
            try SixJ.git(["config", "commit.gpgsign", "false"], in: work)
            try SixJ.write("a.txt", "base\n", in: work)
            try SixJ.git(["add", "a.txt"], in: work)
            try SixJ.git(["commit", "-q", "-m", "initial"], in: work)
            try SixJ.git(["worktree", "add", "-q", "-b", "chat", chat], in: work)
            try SixJ.write("a.txt", "chat\n", in: chat)
            try SixJ.git(["commit", "-q", "-am", "chat edit"], in: chat)
            try SixJ.write("a.txt", "main\n", in: work)
            try SixJ.git(["commit", "-q", "-am", "main edit"], in: work)
            let stopped = try SixJ.git(["rebase", "main"], in: chat, allowFailure: true)
            guard stopped.status != 0, SixJ.exists(admin + "/rebase-merge") else { throw SixJFailure("the rebase did not stop") }
        } catch {
            try? FileManager.default.removeItem(atPath: scratch)
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: scratch) }
}

@Suite("round 6j: End Rebase and a cancellation", .hostGitTestTrust, .localGitTransport)
struct HostGitEndRebaseRoundSixJTests {
    /// Z6i-8: `rebase --quit` succeeds, then the task is cancelled right before `symbolic-ref` (the runner's pre-spawn seam
    /// cancels the task that runs the call). The rebase IS over, so the call returns `.endedHeadNotRestored(reason: "the
    /// operation was cancelled")` instead of throwing `CancellationError`; the rebase is no longer in progress.
    /// Before: the cancellation was rethrown and the caller said "couldn't end the rebase" (false: it ended).
    /// Revert (row j-er-cancel): HostGitPlumbingCommit.swift `endRebaseKeepingChanges`: the `catch is CancellationError`
    /// arm → `throw CancellationError()` (the call throws and the test FAILS).
    @Test func aCancellationAfterTheRebaseEndedSaysItEnded() async throws {
        let f = try SixJRebaseFixture()
        defer { f.remove() }
        let cancelled = SixJBox()
        let hook: @Sendable (String) -> Void = { verb in
            guard verb == "symbolic-ref", cancelled.first() else { return }
            withUnsafeCurrentTask { $0?.cancel() }
            cancelled.set("yes")
        }
        let (chat, trust) = (f.chat, f.trust)
        // The call runs in its own task: the cancellation reaches it, never the test's own task.
        let call = Task { () async throws -> HostGitPlumbingCommit.EndRebaseOutcome in
            try await HostGitTrust.$override.withValue(trust) {
                try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
                    try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: chat, branch: "chat")
                }
            }
        }
        let outcome = try await call.value
        try #require(cancelled.value == "yes", "the seam never cancelled the call")
        #expect(outcome == .endedHeadNotRestored(reason: "the operation was cancelled"), "outcome: \(outcome)")
        #expect(!SixJ.exists(f.admin + "/rebase-merge"), "the rebase is still in progress")
    }
}

// MARK: - P-3: the promotion's holder probe

@Suite("round 6j: the holder probe reads the full symbolic ref", .hostGitTestTrust, .localGitTransport)
struct HostGitHolderProbeRoundSixJTests {
    /// P-3 (H3-D213): with a TAG named `main` beside the branch `main`, the probe of the checkout on `main` answers `main`.
    /// Before: `symbolic-ref --short HEAD` printed `heads/main` (git disambiguates with the tag) and the promotion refused
    /// a holder that had not changed (the suites run's `theTrunkResyncMergesTheShippedCommit`).
    /// Revert (row j-probe-tag): GitOperationSafety.swift `probe`: `["symbolic-ref", "--quiet", "HEAD"]` →
    /// `["symbolic-ref", "--quiet", "--short", "HEAD"]` (and `branchName(fromSymbolicRef:)` may stay).
    @Test func aTagNamedLikeTheBranchDoesNotStopAPromotion() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        try SixJ.git(["tag", "main", try SixJ.tip("refs/heads/main", in: root)], in: root)
        let probe = await GitOperationSafety.probe(root, git: GitRunner())
        #expect(probe.headBranch == "main", "headBranch: \(probe.headBranch ?? "nil")")
    }

    /// P-3: the pure cut: `refs/heads/` is removed by bytes; a HEAD that names another ref keeps its full name (no short
    /// branch name equals it: fails closed); nothing but the prefix is no branch.
    /// Revert: GitOperationSafety.swift `branchName(fromSymbolicRef:)`: the `return full` of the guard → `return
    /// String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)` (a `refs/remotes/o/x` answer loses its prefix).
    @Test func theSymbolicRefIsCutAtRefsHeadsByBytes() {
        #expect(GitOperationSafety.branchName(fromSymbolicRef: "refs/heads/main\n") == "main")
        #expect(GitOperationSafety.branchName(fromSymbolicRef: "refs/heads/a/b") == "a/b")
        #expect(GitOperationSafety.branchName(fromSymbolicRef: "refs/heads/heads/main") == "heads/main")
        #expect(GitOperationSafety.branchName(fromSymbolicRef: "refs/remotes/o/x\n") == "refs/remotes/o/x")
        #expect(GitOperationSafety.branchName(fromSymbolicRef: "refs/heads/") == "refs/heads/")
    }
}
#endif
