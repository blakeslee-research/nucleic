// Round 6i, writer 6i-W2 (`.orchestra-notes/h3-6i-w2.md`): the call sites, the journal, promotion, the trunk (with part K's
// K-7, the trunk summary) and End Rebase's body.
//
// - Z6h-2 (H3-D182): the rebase arm lands exactly the tip its after-rebase check confirmed, and refuses BEFORE the rebase
//   when the chat's branch no longer names the journaled source commit.
// - Z6h-6: "signed commit" is said only for a commit the call created.
// - Z6h-3 (H3-D183): an agent's own merge in the chat's worktree is never ended by the parent update or the resync.
// - Z6h-5: the resync, the trunk's resync and the parent update's diff use ids passed in, never a name read again.
// - X6h-3 (H3-D178): explicit small read limits at the cheap reads.
// - X-§7a: a pre-land hook's two streams keep at most 1 MiB each.
// - T6h-6 / T6h-4: `endRebaseKeepingChanges` returns an outcome; `stoppedRebaseBranch` reads `head-name` by descriptor.
// - K-7: the trunk summary is read, written and removed through the held sidecar folder, never by path.
// - T6h-10: the message M29 `.trunk` promises that set-up makes a trashed `.nucleic` again.
//
// Real git in throwaway repositories (`GitTestRepo`'s folders, or `nucleic-tests-6i2-<8 hex>` scratch folders). Set-up steps
// that stand for the user's or an agent's own git use plain git through `SixI.git`, bounded (30 s). POSIX and DEBUG only
// (task-local seams). Every suite carries `.hostGitTestTrust` and `.localGitTransport`; the tests that need a folder inside
// an agent-writable root inject their trust snapshot with `HostGitTrust.$override`. Each test names its revert.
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

private struct SixIFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A value a `@Sendable` seam records and the test reads (the seam must have been reached, or a pass proves nothing).
private final class SixIBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var fired = false
    private var verbs: [String] = []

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

    func record(_ verb: String) {
        lock.lock()
        verbs.append(verb)
        lock.unlock()
    }

    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return verbs
    }
}

private enum SixI {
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
            .appendingPathComponent("nucleic-tests-6i2-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
        guard try await AsyncTestLatch.runProcess(process, within: 30) else {
            throw SixIFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixIFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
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
            .appendingPathComponent("nucleic-tests-6i2-out-\(UUID().uuidString)")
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
            throw SixIFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixIFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    /// Commits a new file `name` on whatever branch the checkout at `directory` is on; returns the new commit.
    static func commitFile(_ name: String, contents: String? = nil, in directory: String) async throws -> String {
        try Data((contents ?? "\(name)\n").utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try await git(["add", "--", name], in: directory)
        try await git(["commit", "-q", "-m", "late " + name], in: directory)
        return try await git(["rev-parse", "HEAD"], in: directory).out
    }

    static func tip(_ ref: String, in directory: String) async throws -> String {
        try await git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    static func isAncestor(_ ancestor: String, of descendant: String, in directory: String) async -> Bool {
        (try? await git(["merge-base", "--is-ancestor", ancestor, descendant], in: directory, allowFailure: true))?.status == 0
    }

    static func holds(_ ref: String, _ path: String, in directory: String) async -> Bool {
        (try? await git(["cat-file", "-e", "\(ref):\(path)"], in: directory, allowFailure: true))?.status == 0
    }

    /// Whether `MERGE_HEAD` exists for the checkout at `directory`.
    static func mergeInProgress(in directory: String) async -> Bool {
        (try? await git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: directory, allowFailure: true))?.status == 0
    }

    /// `realpath` of an existing path (macOS keeps `/private` and `/System/Volumes/Data` as `realpath` gives them).
    static func canonical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// A fresh canonical scratch folder named `nucleic-tests-6i2-<8 hex>`.
    static func scratch() throws -> String {
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6i2-\(token)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return canonical(raw)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func entries(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// A chat worktree off `main` with one committed file (`feature.txt`).
    static func chat(
        _ repo: GitTestRepo, slug: String, file: String = "feature.txt", contents: String = "f\n"
    ) async throws -> (manager: GitWorktreeManager, project: Project, worktree: Worktree) {
        let manager = GitWorktreeManager()
        let project = repo.project()
        let worktree = try await manager.create(for: .generate(), in: project, base: "main", slug: slug)
        try repo.write(file, contents, in: worktree.path)
        try await manager.finalize(worktree, commit: .auto(message: "feature"))
        return (manager, project, worktree)
    }

    /// Makes `main` move (a commit in the repository's own checkout).
    static func moveMain(_ repo: GitTestRepo) async throws {
        try repo.write("m.txt", "m\n")
        try await repo.plain(["add", "m.txt"])
        try await repo.plain(["commit", "-q", "-m", "main moved"])
    }

    /// A commit object with `parent`'s tree whose message is `bodyBytes` bytes long (and, when `gpgsig`, a header that looks
    /// like a signature); written with `hash-object` (the object only: no ref moves).
    static func commitObject(
        parent: String, bodyBytes: Int, gpgsig: Bool, in directory: String, scratch: String
    ) async throws -> String {
        let tree = try await git(["rev-parse", "--verify", parent + "^{tree}"], in: directory).out
        var object = "tree \(tree)\nparent \(parent)\n"
            + "author Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
            + "committer Nucleic Test <test@nucleic.invalid> 1700000000 +0000\n"
        if gpgsig {
            object += "gpgsig -----BEGIN SSH SIGNATURE-----\n placeholder-not-a-signature\n -----END SSH SIGNATURE-----\n"
        }
        object += "\n6i2 commit\n"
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

    /// A trunk with one landing (`a.txt`). Nil (after recording an issue) when the set-up's own landing failed.
    static func trunk(_ repo: GitTestRepo) async throws -> (trunk: NvrsionTrunk, path: String)? {
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        try repo.write("a.txt", "a\n", in: trunkPath)
        let landed = await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
        guard case .landed = landed else {
            Issue.record("expected a landing, got \(landed)")
            return nil
        }
        return (trunk, trunkPath)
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

// MARK: - Z6h-2, Z6h-6, Z6h-3: the rebase arm, "signed", the agent's own merge

@Suite("round 6i: the rebase lands the checked tip; only a commit this call made is signed", .hostGitTestTrust, .localGitTransport)
struct HostGitRebaseArmRoundSixITests {
    /// A commit on top of `main`'s tip with the same tree (a child of the target's tip, so the after-rebase rule
    /// `contains(base)` holds for it), made with `commit-tree`; no ref moves.
    private static func childOfMain(in root: String) async throws -> String {
        let base = try await SixI.tip("main", in: root)
        let tree = try await SixI.git(["rev-parse", "--verify", base + "^{tree}"], in: root).out
        return try await SixI.git(["commit-tree", tree, "-p", base, "-m", "x on top of the target"], in: root).out
    }

    /// Z6h-2: the chat's branch is moved to `X` (a child of the target's tip) on the first runner call AFTER the
    /// after-rebase check (the `merge-base --is-ancestor` of its rule is the last call of that check; the next call is the
    /// fast-forward's pre-check, or, before this round, the by-name read of the chat's tip). The ship lands the tip the
    /// check confirmed, never `X`.
    /// Before (round 6h): the tip was read again by name right there and the target was fast-forwarded to `X`.
    /// Revert (row i-rebase-tip): WorktreeManager.swift `integrate`, `.rebase` arm: `let chatTip = try await
    /// checkedOutcome(…)` → `_ = try await checkedOutcome(…)` followed by the by-name read of
    /// `refs/heads/\(worktree.branch)^{commit}` in `mergeDir` as `chatTip`.
    @Test func aChatBranchMovedAfterTheRebaseIsNotLanded() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixI.chat(repo, slug: "six-i-after")
        try await SixI.moveMain(repo)
        let root = repo.root
        let moved = try await Self.childOfMain(in: root)
        let chatRef = "refs/heads/" + wt.branch
        let rebased = SixIBox(), ancestorSeen = SixIBox(), movedBox = SixIBox()
        let hook: @Sendable (String) -> Void = { verb in
            if verb == "rebase" { rebased.set("yes"); return }
            guard rebased.value == "yes" else { return }
            if verb == "merge-base" { ancestorSeen.set("yes"); return }
            guard ancestorSeen.value == "yes", movedBox.first() else { return }
            let ok = (try? SixI.blockingGit(["update-ref", chatRef, moved], in: root)) != nil
            movedBox.set(ok ? "yes" : "")
        }
        let result = try? await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        }
        try #require(movedBox.value == "yes", "the chat's branch was never moved after the check")
        #expect(try await SixI.tip("main", in: root) != moved, "the target was brought to the commit the chat was moved to")
        #expect(!(await SixI.isAncestor(moved, of: "main", in: root)))
        if case .clean(_, let landed)? = result {
            #expect(landed != moved)
            #expect(try await SixI.tip("main", in: root) == landed)
        }
    }

    /// Z6h-3 (MF-Z1's script): the agent's own merge of `main` into the chat stopped on `f.txt` and `h.txt`; `f.txt` was
    /// resolved and staged. `updateFromParent` runs while that merge is in progress: git refuses to merge, the unmerged
    /// `h.txt` reads as a conflict, and the app must NOT end the merge (`reset --merge` would lose the resolution):
    /// `MERGE_HEAD` stays, `f.txt` stays staged as resolved, `h.txt` stays unmerged, and no `reset` was spawned.
    /// Before: the failed-result path ended the merge (`endAppMerge`).
    /// Revert (row i-agentmerge): WorktreeManager.swift `updateFromParent`: `mergeHeadBefore == false, ` removed from the
    /// `if mergeHeadBefore == false, !conflicts.isEmpty {` of the result path.
    @Test func anAgentsOwnMergeIsNeverEnded() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-i-agent-merge")
        let chat = wt.path
        _ = try await SixI.commitFile("f.txt", contents: "chat f\n", in: chat)
        _ = try await SixI.commitFile("h.txt", contents: "chat h\n", in: chat)
        let root = repo.root
        _ = try await SixI.commitFile("f.txt", contents: "main f\n", in: root)
        _ = try await SixI.commitFile("h.txt", contents: "main h\n", in: root)
        let stopped = try await SixI.git(["merge", "main"], in: chat, allowFailure: true)
        let merging = await SixI.mergeInProgress(in: chat)
        try #require(stopped.status != 0 && merging, "the agent's merge did not stop")
        try Data("resolved f\n".utf8).write(to: URL(fileURLWithPath: chat + "/f.txt"))
        try await SixI.git(["add", "f.txt"], in: chat)
        let unmergedBefore = try await SixI.git(["ls-files", "-u"], in: chat).out

        let calls = SixIBox()
        let hook: @Sendable (String) -> Void = { calls.record($0) }
        _ = try? await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["f.txt"])
        }
        #expect(!calls.recorded.isEmpty, "the update spawned no git call")
        #expect(await SixI.mergeInProgress(in: chat), "the agent's merge was ended")
        #expect(!calls.recorded.contains("reset"), "a reset was spawned: \(calls.recorded)")
        #expect(try await SixI.git(["show", ":f.txt"], in: chat).out == "resolved f", "the staged resolution was lost")
        #expect(try await SixI.git(["ls-files", "-u"], in: chat).out == unmergedBefore, "the unmerged entries changed")
    }

}

// MARK: - Z6h-5: ids passed in

// MARK: - X6h-3: explicit limits at the cheap reads

// MARK: - X-§7a: the pre-land hook's drains

// MARK: - T6h-6, T6h-4: End Rebase's body

// MARK: - K-7, T6h-10: the trunk summary and the trashed `.nucleic`

#endif
