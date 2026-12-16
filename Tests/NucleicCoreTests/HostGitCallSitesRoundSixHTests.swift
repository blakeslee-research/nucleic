// Round 6h, the call sites (writer W4; `.orchestra-notes/h3-6h-plan.md`, section 4, 6h-W4): the answers to review Z of
// round 6g at the porcelain call sites, the End Rebase action's git half, and the move's relocator steps.
//
// - Z6g-10 (H3-D161): every porcelain merge, fast-forward and rebase names the COMMIT ID the app read, never a branch name
//   git resolves again while it runs. Each site's test moves the branch NAME the old code passed, right before git runs
//   (`HostGitPlumbingCommit.testAfterPorcelainHeadCheck` where the site has that seam; the runner's
//   `GitRunner.HostGitTestHooks.beforeSpawnCheck` for the two squashes, which have none), and checks that what git merged
//   is the commit the app read. Two pins state the limit (refs are agent-writable).
// - Z6g-11 (H3-D162): a refusal after the resync's merge records nothing in the ship's journal, so the set-aside changes
//   of the target checkout are restored.
// - Z6g-19: the after-call refusal names its cause (`branchMoved`) and says "stays in the list" only when `journaled`.
// - H3-D170: `endRebaseKeepingChanges` (the End Rebase action's git half): `rebase --quit` through the runner, then HEAD
//   re-attached, no file checked out; a linked rebase state folder refuses before git runs.
// - AU-3 (H3-D172): `SQUASH_MSG` is removed through a descriptor of the held git folder.
// - Z6g-15, Z6g-17 (H3-D165): the move's reservation, copy into the reserved folder, and the repair that skips an entry it
//   cannot find. X-N1: a dangling link counts as taken for a clone's destination.
//
// Real git in throwaway repositories. Set-up steps that stand for the user's or an agent's own git use plain git through
// `SixH.git`, bounded (30 s, then killed). POSIX and DEBUG only (task-local seams). Every suite carries `.hostGitTestTrust`
// (an isolated data root, a home that is not the developer's) and `.localGitTransport`; the suites that need a repository
// inside an agent-writable root inject their trust snapshot with `HostGitTrust.$override` (and the pending root with
// `HostGitTrust.$pending`), as round 6g's relocator suite does. Temporary folders: `GitTestRepo`'s, or `nucleic-tests-6h4-…`.
// Each test's comment says why it fails on the code before this round and names the revert.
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

private struct SixHFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A value a `@Sendable` seam records and the test reads (the seam must have been reached, or a pass proves nothing).
private final class SixHBox: @unchecked Sendable {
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

private enum SixH {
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
            .appendingPathComponent("nucleic-tests-6h4-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
        guard try await AsyncTestLatch.runProcess(process, within: 30) else {
            throw SixHFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixHFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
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
            .appendingPathComponent("nucleic-tests-6h4-out-\(UUID().uuidString)")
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
            throw SixHFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw SixHFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    /// Commits a new file `name` on whatever branch the checkout at `directory` is on; returns the new commit.
    static func commitFile(_ name: String, in directory: String) async throws -> String {
        try Data("\(name)\n".utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try await git(["add", "--", name], in: directory)
        try await git(["commit", "-q", "-m", "late " + name], in: directory)
        return try await git(["rev-parse", "HEAD"], in: directory).out
    }

    /// `commitFile` for the product's synchronous test hooks only (see `blockingGit`).
    static func blockingCommitFile(_ name: String, in directory: String) throws -> String {
        try Data("\(name)\n".utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try blockingGit(["add", "--", name], in: directory)
        try blockingGit(["commit", "-q", "-m", "late " + name], in: directory)
        return try blockingGit(["rev-parse", "HEAD"], in: directory).out
    }

    static func tip(_ ref: String, in directory: String) async throws -> String {
        try await git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    /// `merge-base --is-ancestor ancestor descendant` said yes.
    static func isAncestor(_ ancestor: String, of descendant: String, in directory: String) async -> Bool {
        (try? await git(["merge-base", "--is-ancestor", ancestor, descendant], in: directory, allowFailure: true))?.status == 0
    }

    /// Whether `<ref>:<path>` names an object.
    static func holds(_ ref: String, _ path: String, in directory: String) async -> Bool {
        (try? await git(["cat-file", "-e", "\(ref):\(path)"], in: directory, allowFailure: true))?.status == 0
    }

    static func subject(_ ref: String, in directory: String) async -> String? {
        try? await git(["log", "-1", "--format=%s", ref], in: directory).out
    }

    /// A fresh canonical scratch folder named `nucleic-tests-6h4-<tag>-…`.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6h4-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return PlumbingGit.canonical(raw)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    static func entries(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    static func mode(_ path: String) -> Int? {
        guard let value = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] else { return nil }
        if let number = value as? NSNumber { return number.intValue & 0o7777 }
        if let number = value as? Int { return number & 0o7777 }
        return nil
    }

    /// The admin directory (`<C>/worktrees/<name>`) of the linked worktree at `workTree`, from its `.git` file.
    static func adminDirectory(ofWorktree workTree: String) throws -> String {
        let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
        guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
            throw SixHFailure("no gitdir pointer")
        }
        let target = String(line.dropFirst("gitdir: ".count))
        return target.hasPrefix("/") ? target : PlumbingGit.canonical(workTree + "/" + target)
    }

    /// The journal's records of `kind` for the repository at `root`.
    static func records(kind: String, in root: String) async throws -> [GitOperationRecord] {
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        return try journal.entries().compactMap { entry in
            if case .record(let record) = entry, record.kind == kind { return record }
            return nil
        }
    }

    /// A chat worktree off `main` with one committed file (`feature.txt`), as round 6g's scenarios build it.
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

    /// A trunk with one landing (`a.txt`), as round 6g's promotion scenarios build it. Nil (after recording an issue)
    /// when the set-up's own landing failed.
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
}

// MARK: - Z6g-10: merges, fast-forwards and rebases by the commit id the app read

@Suite("round 6h: every porcelain merge names the commit the app read", .hostGitTestTrust, .localGitTransport)
struct HostGitMergeByIdRoundSixHTests {
    /// `integrate`'s merge: right after the pre-check (inside the wrapper, right before git runs) the agent commits on the
    /// chat's branch. The target gets the journaled tip, not the new commit, which stays on the chat's branch.
    /// Before (round 6g): `merge … <chat branch>`; git resolved the name at run time and merged the agent's late commit
    /// (and the report still passed: the target contained the journaled tip).
    /// Revert (6c, row h-merge-oid): WorktreeManager.swift `integrate`, `.merge` arm: `try Self.operand(sourceOID)` →
    /// `try Self.operand(worktree.branch)`.
    @Test func theMergeLandsTheJournaledTip() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-merge")
        let root = repo.root
        let chat = wt.path
        let journaled = try await SixH.tip("refs/heads/" + wt.branch, in: root)
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.merge", late.first() else { return }
            late.set((try? SixH.blockingCommitFile("late.txt", in: chat)) ?? "")
        }
        let result = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
        }
        let lateCommit = try #require(late.value, "the site was never reached")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(await SixH.isAncestor(journaled, of: landed, in: root))
        #expect(!(await SixH.isAncestor(lateCommit, of: "main", in: root)), "the agent's late commit was merged")
        #expect(await SixH.isAncestor(lateCommit, of: "refs/heads/" + wt.branch, in: root), "the late commit was lost")
    }

    /// `integrate`'s fast-forward: right after its pre-check, the agent commits on the chat's branch. The target is brought
    /// to `chatTip`, the commit read before the check, and the ship reports exactly that.
    /// Before (round 6g): `merge --ff-only <chat branch>` landed the late commit; the after-call rule `.equals(chatTip)`
    /// then refused the ship with M17c (a false "HEAD was changed" until round 6h's cause, Z6g-19).
    /// Revert (6c, row h-ff-oid): WorktreeManager.swift `integrate`, the fast-forward: `try Self.operand(chatTip)` →
    /// `try Self.operand(worktree.branch)`.
    @Test func aCommitAddedBeforeTheFastForwardIsNotLanded() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-ff")
        try repo.write("m.txt", "m\n")
        try await repo.plain(["add", "m.txt"])
        try await repo.plain(["commit", "-q", "-m", "main moved"])
        let root = repo.root
        let chat = wt.path
        let chatRef = "refs/heads/" + wt.branch
        let read = SixHBox()
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.fastForward", late.first() else { return }
            read.set((try? SixH.blockingGit(["rev-parse", "--verify", chatRef + "^{commit}"], in: root).out) ?? "")
            late.set((try? SixH.blockingCommitFile("late.txt", in: chat)) ?? "")
        }
        let result = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        }
        let chatTip = try #require(read.value, "the site was never reached")
        let lateCommit = try #require(late.value)
        try #require(!chatTip.isEmpty && !lateCommit.isEmpty, "the set-up inside the seam failed")
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(landed == chatTip)
        #expect(try await SixH.tip("main", in: root) == chatTip)
        #expect(!(await SixH.isAncestor(lateCommit, of: "main", in: root)))
    }

}

// MARK: - Z6g-11, Z6g-19: the resync's refusal and the after-call cause

// MARK: - H3-D170, AU-3: End Rebase's git half, SQUASH_MSG

// MARK: - Z6g-15, Z6g-17, X-N1: the move's relocator steps, the clone's destination

#endif
