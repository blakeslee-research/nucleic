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
    static func commitFile(_ name: String, in directory: String) throws -> String {
        try Data("\(name)\n".utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try git(["add", "--", name], in: directory)
        try git(["commit", "-q", "-m", "late " + name], in: directory)
        return try git(["rev-parse", "HEAD"], in: directory).out
    }

    static func tip(_ ref: String, in directory: String) throws -> String {
        try git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    /// `merge-base --is-ancestor ancestor descendant` said yes.
    static func isAncestor(_ ancestor: String, of descendant: String, in directory: String) -> Bool {
        (try? git(["merge-base", "--is-ancestor", ancestor, descendant], in: directory, allowFailure: true))?.status == 0
    }

    /// Whether `<ref>:<path>` names an object.
    static func holds(_ ref: String, _ path: String, in directory: String) -> Bool {
        (try? git(["cat-file", "-e", "\(ref):\(path)"], in: directory, allowFailure: true))?.status == 0
    }

    static func subject(_ ref: String, in directory: String) -> String? {
        try? git(["log", "-1", "--format=%s", ref], in: directory).out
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

/// A repository `Q/r` (on `main`: `a.txt` "base", `b.txt` "b") inside the agent-writable root `Q` = `<scratch>/q`, and a
/// folder of the user's at `<scratch>/outside`, outside every root. Every path is canonical.
private struct SixHRootFixture {
    let scratch: String
    let root: String
    let work: String
    let outside: String

    var common: String { work + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }

    init() throws {
        scratch = try SixH.scratch("root")
        root = scratch + "/q"
        work = root + "/r"
        outside = scratch + "/outside"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            try SixH.git(["init", "-q", "-b", "main", work], in: work)
            try SixH.git(["config", "user.name", "Nucleic Test"], in: work)
            try SixH.git(["config", "user.email", "test@nucleic.invalid"], in: work)
            try SixH.git(["config", "commit.gpgsign", "false"], in: work)
            try Data("base\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data("b\n".utf8).write(to: URL(fileURLWithPath: work + "/b.txt"))
            try SixH.git(["add", "a.txt", "b.txt"], in: work)
            try SixH.git(["commit", "-q", "-m", "initial"], in: work)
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

    func inPendingScope<T>(_ newRoot: String, _ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) {
            try await HostGitTrust.$pending.withValue(newRoot) { try await body() }
        }
    }

    func folder(_ path: String, holding file: String? = nil) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        if let file { try Data("kept\n".utf8).write(to: URL(fileURLWithPath: path + "/" + file)) }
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
        let journaled = try SixH.tip("refs/heads/" + wt.branch, in: root)
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.merge", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: chat)) ?? "")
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
        #expect(SixH.isAncestor(journaled, of: landed, in: root))
        #expect(!SixH.isAncestor(lateCommit, of: "main", in: root), "the agent's late commit was merged")
        #expect(SixH.isAncestor(lateCommit, of: "refs/heads/" + wt.branch, in: root), "the late commit was lost")
    }

    /// `integrate`'s squash: right before git's `merge --squash` spawns (the runner's last check) the agent commits a new
    /// file on the chat's branch. The squash lands the journaled tip's content only.
    /// Before (round 6g): `merge --squash <chat branch>` squashed the late file into the target.
    /// Revert (6c, row h-squash-oid): WorktreeManager.swift `integrate`, `.squash` arm: `try Self.operand(sourceOID)` →
    /// `try Self.operand(worktree.branch)`.
    @Test func theSquashLandsTheJournaledTip() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-squash")
        let root = repo.root
        let chat = wt.path
        let late = SixHBox()
        let hook: @Sendable (String) -> Void = { verb in
            guard verb == "merge", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: chat)) ?? "")
        }
        let result = try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .squash)
        }
        let lateCommit = try #require(late.value, "the squash never spawned")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        guard case .clean = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(SixH.holds("main", "feature.txt", in: root))
        #expect(!SixH.holds("main", "late.txt", in: root), "the agent's late file was squashed into the target")
    }

    /// `integrate`'s rebase: right before git's `rebase` spawns, the agent commits on the TARGET branch. The chat's branch
    /// is rebased onto the target commit the app read (`base`), never onto the late one; the late commit is not lost (the
    /// fast-forward then cannot land, which is what the ship reports).
    /// Before (round 6g): `rebase <target name>` replayed the chat onto the agent's late commit, which then landed.
    /// Revert (6c, row h-rebase-oid): WorktreeManager.swift `integrate`, `.rebase` arm: `try Self.operand(base)` →
    /// `try Self.operand(target.value)`.
    @Test func theRebaseGoesOntoTheTargetTipItRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-rebase")
        try repo.write("m.txt", "m\n")
        try await repo.plain(["add", "m.txt"])
        try await repo.plain(["commit", "-q", "-m", "main moved"])
        let root = repo.root
        let base = try SixH.tip("main", in: root)
        let late = SixHBox()
        let hook: @Sendable (String) -> Void = { verb in
            guard verb == "rebase", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: root)) ?? "")
        }
        _ = try? await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        }
        let lateCommit = try #require(late.value, "the rebase never spawned")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        let chatBranch = "refs/heads/" + wt.branch
        #expect(SixH.isAncestor(base, of: chatBranch, in: root), "the chat was not rebased onto the target it read")
        #expect(!SixH.isAncestor(lateCommit, of: chatBranch, in: root), "the chat was rebased onto the agent's commit")
        #expect(SixH.isAncestor(lateCommit, of: "main", in: root), "the agent's commit on the target was lost")

        // Round 6i (Z-T2; Z6h-7's stated behaviour, pinned): the fast-forward could not land (the target holds a commit the
        // chat's tip does not), the settlement cannot prove that move is this ship's, so the ship's record is an attention
        // record, and the NEXT ship on this target is refused with `pendingRecovery` until the user acknowledges it.
        let records = try await SixH.records(kind: GitOperationRecord.integrateKind, in: root)
        #expect(records.count == 1, "records: \(records.map(\.phase))")
        #expect(records.first?.phase == .needsAttention, "the ship's record: \(records.map(\.phase))")
        var blocked = false
        do {
            _ = try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        } catch let error as GitOperationJournalError {
            if case .pendingRecovery = error { blocked = true }
        } catch {}
        #expect(blocked, "the next ship was not refused with pendingRecovery")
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
            read.set((try? SixH.tip(chatRef, in: root)) ?? "")
            late.set((try? SixH.commitFile("late.txt", in: chat)) ?? "")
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
        #expect(try SixH.tip("main", in: root) == chatTip)
        #expect(!SixH.isAncestor(lateCommit, of: "main", in: root))
    }

    /// The chat's resync after a ship: right after its pre-check, the agent commits on the target branch. The chat's branch
    /// gets the target commit the app read and journaled (`merged`), not the late one; the merge message is git's usual
    /// wording for the target's name.
    /// Before (round 6g): `merge --no-edit <target name>` merged the late commit into the chat's branch.
    /// Revert (6c, row h-resync-oid): WorktreeManager.swift `resyncBranch`: `try Self.operand(merged)` →
    /// `try Self.operand(target.value)`.
    @Test func theResyncMergesTheTargetTipItRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-resync")
        let root = repo.root
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "resyncBranch", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: root)) ?? "")
        }
        // A squash, so that the resync is a real merge (a merge commit with the app's message).
        let result = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .squash)
        }
        let lateCommit = try #require(late.value, "the resync was never reached")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        let chatBranch = "refs/heads/" + wt.branch
        #expect(SixH.isAncestor(landed, of: chatBranch, in: root), "the chat was not resynced with the shipped commit")
        #expect(!SixH.isAncestor(lateCommit, of: chatBranch, in: root), "the agent's late commit was merged into the chat")
        #expect(SixH.subject(chatBranch, in: root) == "Merge branch 'main'")
    }

    /// The update from the parent: right after its pre-check, the agent commits on the parent branch. The chat's branch
    /// gets `parentCommit`, the id read before the merge, with git's usual message for the parent's name.
    /// Before (round 6g): `merge --no-edit <parent>` merged the late commit.
    /// Revert (6c, row h-update-oid): WorktreeManager.swift `updateFromParent`: `try Self.operand(parentCommit)` →
    /// `parent`.
    @Test func theParentUpdateMergesTheCommitItRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, _, wt) = try await SixH.chat(repo, slug: "six-h-update")
        try repo.write("m.txt", "m\n")
        try await repo.plain(["add", "m.txt"])
        try await repo.plain(["commit", "-q", "-m", "main moved"])
        let root = repo.root
        let parentCommit = try SixH.tip("main", in: root)
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "updateFromParent", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: root)) ?? "")
        }
        _ = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["m.txt"])
        }
        let lateCommit = try #require(late.value, "the site was never reached")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        let chatBranch = "refs/heads/" + wt.branch
        #expect(SixH.isAncestor(parentCommit, of: chatBranch, in: root))
        #expect(!SixH.isAncestor(lateCommit, of: chatBranch, in: root), "the agent's late commit was merged into the chat")
        #expect(SixH.subject(chatBranch, in: root) == "Merge branch 'main'")
    }

    /// The trunk's promotion: right before git's `merge --squash` spawns in the promotion's private worktree, the agent
    /// lands a new file on the trunk branch. The promotion squashes the trunk commit the app read, without that file.
    /// Before (round 6g): `merge --squash <trunk name>` promoted the late file, never read by the promotion's checks.
    /// Revert (6c, row h-nvr-oid): NvrsionTrunk.swift `trunkPromotionBody`: `try Self.operand(trunkCommit)` → `trunk`.
    @Test func thePromotionSquashesTheTrunkCommitItRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        guard let made = try await SixH.trunk(repo) else { return }
        let (trunk, trunkPath) = (made.trunk, made.path)
        let root = repo.root
        let late = SixHBox()
        let hook: @Sendable (String) -> Void = { verb in
            guard verb == "merge", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: trunkPath)) ?? "")
        }
        let branch = SixH.trunkBranch
        let result = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            await trunk.promote(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p")
        }
        let lateCommit = try #require(late.value, "the squash never spawned")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        guard case .promoted = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        #expect(SixH.holds("main", "a.txt", in: root))
        #expect(!SixH.holds("main", "late.txt", in: root), "the agent's late landing was promoted")
        #expect(SixH.isAncestor(lateCommit, of: "refs/heads/" + branch, in: root), "the late landing was lost")
    }

    /// The trunk's resync after a promotion: right after its pre-check, the agent commits on the base branch. The trunk
    /// gets `baseCommit`, the id read before the merge, with git's usual message for the base's name.
    /// Before (round 6g): `merge --no-edit <base name>` merged the late commit into the trunk.
    /// Revert (6c, row h-trunk-resync-oid): NvrsionTrunk.swift `resyncTrunk`: `try Self.operand(baseCommit)` →
    /// `try Self.operand(base)`.
    @Test func theTrunkResyncMergesTheBaseCommitItRead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        guard let made = try await SixH.trunk(repo) else { return }
        let (trunk, trunkPath) = (made.trunk, made.path)
        let root = repo.root
        let late = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "resyncTrunk", late.first() else { return }
            late.set((try? SixH.commitFile("late.txt", in: root)) ?? "")
        }
        let branch = SixH.trunkBranch
        let result = await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            await trunk.promote(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p")
        }
        let lateCommit = try #require(late.value, "the resync was never reached")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        guard case .promoted(let promoted) = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        let trunkRef = "refs/heads/" + branch
        #expect(SixH.isAncestor(promoted, of: trunkRef, in: root), "the trunk was not resynced with the promotion")
        #expect(!SixH.isAncestor(lateCommit, of: trunkRef, in: root), "the agent's late commit was merged into the trunk")
        #expect(SixH.subject(trunkRef, in: root) == "Merge branch 'main'")
    }

    /// PIN (the stated limit, H3-D161): refs are agent-writable. Right after the merge's pre-check the agent writes the
    /// target ref itself, at the chat's journaled tip. git then finds the target already holding the commit it is told to
    /// merge and makes nothing; the ship reports exactly what the target holds (the journaled tip), and no merge commit
    /// claiming otherwise exists. What landed was the agent's choice; what Nucleic reports is true. Passes before and
    /// after round 6h.
    @Test func aForgedTargetRefIsTheStatedLimit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-forge")
        let root = repo.root
        let journaled = try SixH.tip("refs/heads/" + wt.branch, in: root)
        let forged = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.merge", forged.first() else { return }
            let ok = (try? SixH.git(["update-ref", "refs/heads/main", journaled], in: root)) != nil
            forged.set(ok ? "yes" : "")
        }
        let result = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
        }
        try #require(forged.value == "yes", "the forge was never made")
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to report, got \(result)")
            return
        }
        #expect(landed == journaled)
        #expect(try SixH.tip("main", in: root) == journaled)
    }

    /// PIN (round 6i, Z-T3; the stated limit of H3-D161, the form that matters): refs and HEAD are agent-writable. Right
    /// after the merge's pre-check the agent re-points the target checkout's HEAD at `other` (so git signs the merge
    /// there); right before the app's after-call check reads HEAD (the first `symbolic-ref` spawn after git's `merge`) it
    /// puts HEAD back on `main` and sets `main` to the chat's journaled tip. The ship then reports exactly what the target
    /// holds (the journaled tip), which is true; the merge commit lives on `other`, which the report never claims. What
    /// landed was the agent's choice. Passes before and after round 6i (a pin, not a fix).
    @Test func aHeadSwappedTargetIsTheStatedLimitToo() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-forge-head")
        let root = repo.root
        let journaled = try SixH.tip("refs/heads/" + wt.branch, in: root)
        try SixH.git(["branch", "other", "main"], in: root)
        let swapped = SixHBox()
        let mergeSpawned = SixHBox()
        let restored = SixHBox()
        let afterCheck: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.merge", swapped.first() else { return }
            let ok = (try? SixH.git(["symbolic-ref", "HEAD", "refs/heads/other"], in: root)) != nil
            swapped.set(ok ? "yes" : "")
        }
        let beforeSpawn: @Sendable (String) -> Void = { verb in
            if verb == "merge" { mergeSpawned.set("yes") }
            guard verb == "symbolic-ref", mergeSpawned.value == "yes", restored.first() else { return }
            let ok = (try? SixH.git(["update-ref", "refs/heads/main", journaled], in: root)) != nil
                && (try? SixH.git(["symbolic-ref", "HEAD", "refs/heads/main"], in: root)) != nil
            restored.set(ok ? "yes" : "")
        }
        let result = try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(beforeSpawn) {
            try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(afterCheck) {
                try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
            }
        }
        try #require(swapped.value == "yes", "HEAD was never swapped")
        try #require(restored.value == "yes", "HEAD was never put back")
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to report the stated limit, got \(result)")
            return
        }
        #expect(landed == journaled)
        #expect(try SixH.tip("main", in: root) == journaled)
        #expect(try SixH.tip("other", in: root) != journaled, "the merge was not made on the other branch")
    }

    /// PIN (W4 of round 6g's `alreadyMerged` rule, kept by H3-D161): a target that already holds the chat's journaled tip
    /// (made so before the ship) gets git's "Already up to date": no commit is made, and the ship reports the target
    /// unchanged, which contains the journaled tip. Passes before and after round 6h.
    @Test func anAlreadyMergedSourceReportsTheTargetUnchanged() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-already")
        let root = repo.root
        try SixH.git(["merge", "-q", "--ff-only", wt.branch], in: root)
        let before = try SixH.tip("main", in: root)
        let result = try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to report, got \(result)")
            return
        }
        #expect(landed == before)
        #expect(try SixH.tip("main", in: root) == before)
        let chatTip = try SixH.tip("refs/heads/" + wt.branch, in: root)
        #expect(SixH.isAncestor(chatTip, of: landed, in: root))
    }
}

// MARK: - Z6g-11, Z6g-19: the resync's refusal and the after-call cause

@Suite("round 6h: the resync's refusal and the cause of an after-call refusal", .hostGitTestTrust, .localGitTransport)
struct HostGitResyncOutcomeRoundSixHTests {
    /// The target checkout holds an untracked file the ship sets aside; right after the resync's pre-check the chat's HEAD
    /// is re-pointed at another branch (`other`, at the chat's tip), as an agent's `git switch` does. The resync's check
    /// after the merge refuses (M17c's banner, `branch-after`), and the ship still ends as any ship: `.clean`, the
    /// set-aside file back in the target checkout, the stash gone, no journal record left.
    /// Before (round 6g): the refusal wrote `.needsAttention` into the ship's record (terminal), so `settle` never
    /// restored the file while the ship reported `.clean`.
    /// Revert (6c, row h-resync): WorktreeManager.swift `resyncBranch`: round 6g's attention block back (the
    /// `keepsAttention` flag with its `defer`, and the `lease.update { … .needsAttention }` in the after-call `catch`).
    @Test func aResyncRefusalStillRestoresTheSetAsideChanges() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixH.chat(repo, slug: "six-h-resync-stash")
        let root = repo.root
        try SixH.git(["branch", "other", wt.branch], in: root)
        try repo.write("dirt.txt", "dirt\n")
        let admin = try SixH.adminDirectory(ofWorktree: wt.path)
        let seen = SixHBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "resyncBranch", seen.first() else { return }
            try? Data("ref: refs/heads/other\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))
            seen.set("yes")
        }
        let capture = HostGitLogCapture()
        let result = try await HostGitNotices.$testCapture.withValue(capture) {
            try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
                try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
            }
        }
        try #require(seen.value == "yes", "the resync was never reached")
        guard case .clean = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(capture.notices.contains {
            $0.kind == .operationInProgress && $0.verb == HostGitUnexpectedHead.afterCallNoticeVerb
        }, "the resync's refusal posted no banner")
        #expect(repo.read("dirt.txt") == "dirt\n", "the set-aside file was not restored")
        #expect(try SixH.git(["stash", "list"], in: root).out.isEmpty, "the ship's stash was left")
        let records = try await SixH.records(kind: GitOperationRecord.integrateKind, in: root)
        #expect(records.isEmpty, "the ship's record did not complete: \(records.map(\.phase))")
    }

    /// The check after a porcelain call names its cause. With HEAD still on the expected branch and that branch failing
    /// the rule, the refusal has `branchMoved`, posts the verb `branch-moved` and its text is M17c's "the branch was
    /// moved" form; with HEAD on another branch it is the HEAD form (`branch-after`). `journaled` is passed through.
    /// Before (round 6g): one form ("its HEAD was changed"), for both, and "stays in the list" at every site.
    /// Revert (6c, row h-cause): HostGitPlumbingCommit.swift `requireExpectedOutcome`: `let branchMoved = onExpected` →
    /// `let branchMoved = false`.
    @Test func aBranchMovedAfterTheCallNamesThatCause() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let tip = try SixH.tip("main", in: root)

        // HEAD on `main`; the rule refuses `main` as it is (it must have moved past `tip`).
        let first = HostGitLogCapture()
        let moved: (any Error)? = await HostGitNotices.$testCapture.withValue(first) {
            do {
                _ = try await HostGitPlumbingCommit.requireExpectedOutcome(
                    git: GitRunner(), workTree: root, expecting: .branch("main"), occasion: .ship,
                    rule: .contains(tip, notEqual: tip))
                return nil
            } catch {
                return error
            }
        }
        let branchMoved = try #require(moved as? HostGitUnexpectedHead, "no after-call refusal: \(String(describing: moved))")
        #expect(branchMoved.afterCall && branchMoved.branchMoved && !branchMoved.journaled)
        #expect(branchMoved == HostGitUnexpectedHead(
            expected: .branch("main"), found: "refs/heads/main", occasion: .ship, workTree: root, afterCall: true,
            branchMoved: true))
        #expect(branchMoved.description != HostGitUnexpectedHead(
            expected: .branch("main"), found: "refs/heads/main", occasion: .ship, workTree: root,
            afterCall: true).description, "the branch-moved text is the HEAD text")
        #expect(first.notices.contains {
            $0.kind == .operationInProgress && $0.verb == HostGitUnexpectedHead.branchMovedNoticeVerb
        })
        #expect(!first.notices.contains { $0.verb == HostGitUnexpectedHead.afterCallNoticeVerb })

        // HEAD on `other`: the HEAD cause, and `journaled` passed through.
        try SixH.git(["branch", "other"], in: root)
        try SixH.git(["symbolic-ref", "HEAD", "refs/heads/other"], in: root)
        let second = HostGitLogCapture()
        let swapped: (any Error)? = await HostGitNotices.$testCapture.withValue(second) {
            do {
                _ = try await HostGitPlumbingCommit.requireExpectedOutcome(
                    git: GitRunner(), workTree: root, expecting: .branch("main"), occasion: .ship,
                    rule: .equals(tip), journaled: true)
                return nil
            } catch {
                return error
            }
        }
        let headChanged = try #require(swapped as? HostGitUnexpectedHead)
        #expect(headChanged.afterCall && !headChanged.branchMoved && headChanged.journaled)
        #expect(second.notices.contains {
            $0.kind == .operationInProgress && $0.verb == HostGitUnexpectedHead.afterCallNoticeVerb
        })
        #expect(!second.notices.contains { $0.verb == HostGitUnexpectedHead.branchMovedNoticeVerb })
    }
}

// MARK: - H3-D170, AU-3: End Rebase's git half, SQUASH_MSG

@Suite("round 6h: End Rebase and SQUASH_MSG inside an agent-writable root", .hostGitTestTrust, .localGitTransport)
struct HostGitEndRebaseRoundSixHTests {
    /// The 6b-M13 shape, inside an agent-writable root: a chat worktree whose `rebase --autostash main` stopped on a
    /// conflict in `a.txt`, with the change to `b.txt` held as the rebase's autostash. `endRebaseKeepingChanges` ends the
    /// rebase (no `rebase-merge` left), the autostash is in the stash list (one entry, holding the change), HEAD names the
    /// chat's branch again, the branch did not move, and no file was checked out (`a.txt` keeps its conflict, `b.txt` its
    /// content, the index its unmerged entries).
    /// Before (round 6h's W0 stub): nothing happened; the rebase stayed in progress.
    /// Revert (6c, row h-endrebase): HostGitPlumbingCommit.swift `endRebaseKeepingChanges`: the `rebase --quit` lines
    /// removed (the `let quit = …` call and its `guard`): `rebase-merge` stays, the stash list is empty.
    @Test func endRebaseKeepingChangesStoresTheAutostash() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        let chat = f.work + "/.nucleic/worktrees/chat"
        try SixH.git(["worktree", "add", "-q", "-b", "chat", chat], in: f.work)
        try Data("chat\n".utf8).write(to: URL(fileURLWithPath: chat + "/a.txt"))
        try SixH.git(["commit", "-q", "-am", "chat edit"], in: chat)
        try Data("main\n".utf8).write(to: URL(fileURLWithPath: f.work + "/a.txt"))
        try SixH.git(["commit", "-q", "-am", "main edit"], in: f.work)
        try Data("dirty\n".utf8).write(to: URL(fileURLWithPath: chat + "/b.txt"))
        let stopped = try SixH.git(["rebase", "--autostash", "main"], in: chat, allowFailure: true)
        try #require(stopped.status != 0, "the rebase did not stop")
        let admin = f.common + "/worktrees/chat"
        try #require(SixH.exists(admin + "/rebase-merge/autostash"), "the rebase holds no autostash")
        let chatTip = try SixH.tip("refs/heads/chat", in: f.work)
        let a = try Data(contentsOf: URL(fileURLWithPath: chat + "/a.txt"))
        let b = try Data(contentsOf: URL(fileURLWithPath: chat + "/b.txt"))

        // Round 6i (class T, T6h-6): the call returns its outcome (the branch is no longer optional); the old expectations
        // below are unchanged, and `.ended` is added (HEAD was named again).
        let outcome = try await f.trusted {
            try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: chat, branch: "chat")
        }
        #expect(outcome == .ended)

        #expect(!SixH.exists(admin + "/rebase-merge"), "the rebase is still in progress")
        #expect(try SixH.git(["symbolic-ref", "HEAD"], in: chat).out == "refs/heads/chat")
        #expect(try SixH.tip("refs/heads/chat", in: f.work) == chatTip, "the chat's branch moved")
        #expect(try Data(contentsOf: URL(fileURLWithPath: chat + "/a.txt")) == a, "a file was checked out")
        #expect(try Data(contentsOf: URL(fileURLWithPath: chat + "/b.txt")) == b, "a file was checked out")
        let unmerged = try SixH.git(["ls-files", "-u"], in: chat).out
        #expect(!unmerged.isEmpty, "the unmerged entries are gone")
        let stashes = try SixH.git(["stash", "list"], in: chat).out
        #expect(stashes.split(separator: "\n").count == 1, "stash list: \(stashes)")
        #expect(try SixH.git(["show", "stash@{0}:b.txt"], in: chat).out == "dirty")
    }

    /// PIN (the runner's checks before the call, §2 rows 6-7 and AU-2): a `rebase-merge` that is a link (to a folder of the
    /// user's outside every root, holding rebase-state files) is refused before git runs: the call throws, the folder
    /// keeps every file (git's `--quit` would have emptied it), the link stays, HEAD is untouched. The action goes through
    /// the hardened runner, never a plain git.
    @Test func aLinkedRebaseStateIsRefusedBeforeGitRuns() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        let tip = try SixH.tip("main", in: f.work)
        let state = f.outside + "/state"
        try f.folder(state, holding: "keep.txt")
        try Data("refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: state + "/head-name"))
        try Data("\(tip)\n".utf8).write(to: URL(fileURLWithPath: state + "/onto"))
        try Data("\(tip)\n".utf8).write(to: URL(fileURLWithPath: state + "/orig-head"))
        let before = SixH.entries(state)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/rebase-merge", withDestinationPath: state)

        await #expect(throws: (any Error).self) {
            try await f.trusted {
                try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: f.work, branch: "main")
            }
        }
        #expect(SixH.entries(state) == before, "the linked state folder was changed")
        #expect(SixH.isLink(f.common + "/rebase-merge"))
        #expect(try SixH.git(["symbolic-ref", "HEAD"], in: f.work).out == "refs/heads/main")
    }

    /// `SQUASH_MSG` goes only through a descriptor of the held git folder: the folder's own file is removed; a link at the
    /// name is removed as an entry (its target stays); and when the path's `.git` is a link below the root to another
    /// repository's git folder, that repository's `SQUASH_MSG` stays.
    /// Before (round 6g): `FileManager.removeItem(atPath: <gitDir>/SQUASH_MSG)` followed the `.git` link and removed the
    /// other repository's file.
    /// Revert (6c, row h-squashmsg): WorktreeManager.swift `removeSquashMessage`, the POSIX body → `try? FileManager.default
    /// .removeItem(atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))`.
    @Test func theSquashMessageIsRemovedOnlyInTheHeldGitFolder() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        try await f.trusted {
            // The held folder's own file.
            try Data("squash\n".utf8).write(to: URL(fileURLWithPath: f.common + "/SQUASH_MSG"))
            GitWorktreeManager.removeSquashMessage(in: f.common)
            #expect(!SixH.exists(f.common + "/SQUASH_MSG"))

            // A link at the name: the entry goes, its target stays.
            let target = f.outside + "/message.txt"
            try Data("theirs\n".utf8).write(to: URL(fileURLWithPath: target))
            try FileManager.default.createSymbolicLink(atPath: f.common + "/SQUASH_MSG", withDestinationPath: target)
            GitWorktreeManager.removeSquashMessage(in: f.common)
            #expect(!SixH.exists(f.common + "/SQUASH_MSG"))
            #expect(SixH.read(target) == "theirs\n")

            // A `.git` that is a link below the root to another repository's git folder.
            let other = f.outside + "/other.git"
            try f.folder(other)
            try Data("other\n".utf8).write(to: URL(fileURLWithPath: other + "/SQUASH_MSG"))
            let swapped = f.root + "/s"
            try f.folder(swapped)
            try FileManager.default.createSymbolicLink(atPath: swapped + "/.git", withDestinationPath: other)
            GitWorktreeManager.removeSquashMessage(in: swapped + "/.git")
            #expect(SixH.read(other + "/SQUASH_MSG") == "other\n", "another repository's SQUASH_MSG was removed")
        }
    }
}

// MARK: - Z6g-15, Z6g-17, X-N1: the move's relocator steps, the clone's destination

@Suite("round 6h: the move's reservation, copy and repair; the clone's destination", .hostGitTestTrust, .localGitTransport)
struct HostGitMoveStepsRoundSixHTests {
    /// The reservation makes the destination itself and returns the identity of the folder it made (the one
    /// `folderIdentity` gives). A destination that already exists (the folder just made, a folder holding a file, a
    /// dangling link) is refused with `EEXIST` and left exactly as it was: nothing is removed or written into it.
    /// Before (round 6h's W0 stub): every reservation threw `ENOSYS`.
    /// Revert (6c, row h-reserve-body): ProjectRelocator.swift `reserveDestination`, the POSIX body →
    /// `throw SessionFileOpen.Failure(code: ENOSYS)`.
    @Test func aReservationNeverTouchesAnExistingDestination() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        try await f.trusted {
            let parent = f.root + "/moved"
            try f.folder(parent)
            let destination = parent + "/r"
            let identity = try ProjectRelocator.reserveDestination(destination)
            #expect(ProjectRelocator.folderIdentity(destination) == identity)
            #expect(SixH.entries(destination).isEmpty)
            #expect(throws: SessionFileOpen.Failure(code: EEXIST)) { try ProjectRelocator.reserveDestination(destination) }
            #expect(ProjectRelocator.folderIdentity(destination) == identity)

            let taken = f.root + "/taken"
            try f.folder(taken, holding: "theirs.txt")
            #expect(throws: SessionFileOpen.Failure(code: EEXIST)) { try ProjectRelocator.reserveDestination(taken) }
            #expect(SixH.entries(taken) == ["theirs.txt"])

            let dangling = f.root + "/dangling"
            try FileManager.default.createSymbolicLink(atPath: dangling, withDestinationPath: f.outside + "/missing")
            #expect(throws: SessionFileOpen.Failure(code: EEXIST)) { try ProjectRelocator.reserveDestination(dangling) }
            #expect(SixH.isLink(dangling))
            #expect(!SixH.exists(f.outside + "/missing"), "the reservation went through the link")
        }
    }

    /// The copy fills the reserved folder: every top-level entry, hidden ones included, a link copied as a link, and the
    /// top folder's mode. Nothing appears beside the reserved folder.
    /// Before (round 6h's W0 stub): nothing was copied. (Otherwise a pin of the copy's shape.)
    @Test func theCopyKeepsHiddenEntriesAndTheTopMode() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        try await f.trusted {
            let source = f.root + "/src"
            try f.folder(source + "/.hidden", holding: "x.txt")
            try f.folder(source + "/visible", holding: "y.txt")
            try Data("dot\n".utf8).write(to: URL(fileURLWithPath: source + "/.dotfile"))
            try FileManager.default.createSymbolicLink(atPath: source + "/link", withDestinationPath: "visible/y.txt")
            try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: source)
            let besideBefore = SixH.entries(f.root)
            let destination = f.root + "/dst"
            _ = try ProjectRelocator.reserveDestination(destination)
            try ProjectRelocator().copyContents(from: source, into: destination)

            #expect(SixH.entries(destination) == SixH.entries(source))
            #expect(SixH.entries(destination).contains(".hidden") && SixH.entries(destination).contains(".dotfile"))
            #expect(SixH.read(destination + "/.hidden/x.txt") == "kept\n")
            #expect(SixH.read(destination + "/.dotfile") == "dot\n")
            #expect(SixH.isLink(destination + "/link"))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination + "/link") == "visible/y.txt")
            #expect(SixH.mode(destination) == 0o750)
            #expect(SixH.entries(f.root) == (besideBefore + ["dst"]).sorted(), "something was written beside the copy")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source)
        }
    }

    /// The repair runs over the recorded paths in the moved tree; one whose admin entry cannot be found (a chat folder
    /// whose registration is gone) is skipped and returned, and the next recorded worktree is still repaired. Nothing is
    /// registered for the skipped one.
    /// Before (round 6h's W0 stub): nothing was repaired. Without the per-path `catch` the whole repair throws at the first
    /// path.
    /// Revert (6c, row h-skip): ProjectRelocator.swift `repairGitSkipping`: the `do`/`catch` around
    /// `HostGitWorktreeAdmin.repair` removed (a plain `try`).
    @Test func aRepairSkipsAnEntryItCannotFind() async throws {
        let f = try SixHRootFixture()
        defer { f.remove() }
        let kept = f.work + "/.nucleic/worktrees/kept"
        try SixH.git(["worktree", "add", "-q", "-b", "six-h/kept", kept], in: f.work)
        let gone = f.work + "/.nucleic/worktrees/gone"
        try f.folder(gone)
        try Data("gitdir: \(f.common)/worktrees/gone\n".utf8).write(to: URL(fileURLWithPath: gone + "/.git"))

        let relocator = ProjectRelocator()
        let parent = f.root + "/moved"
        try f.folder(parent)
        let moved = parent + "/r"
        try await f.trusted {
            _ = try ProjectRelocator.reserveDestination(moved)
            try relocator.copyContents(from: f.work, into: moved)
        }
        let newGone = ProjectRelocator.rewrite(path: gone, oldRoot: f.work, newRoot: moved)
        let newKept = ProjectRelocator.rewrite(path: kept, oldRoot: f.work, newRoot: moved)
        let skipped = try await f.inPendingScope(moved) {
            try await relocator.repairGitSkipping(newRoot: moved, worktreePaths: [newGone, newKept])
        }

        #expect(skipped == [newGone])
        #expect(SixH.read(newKept + "/.git") == "gitdir: \(moved)/.git/worktrees/kept\n")
        #expect(SixH.read(moved + "/.git/worktrees/kept/gitdir") == "\(newKept)/.git\n")
        #expect(SixH.entries(moved + "/.git/worktrees") == ["kept"])
    }

    /// A clone's destination is free only when nothing is at its name: a dangling link counts as taken, as does a folder.
    /// Before (round 6g): `fileExists` followed the link, so the dangling link's name was picked, and every later step
    /// refused it.
    /// Revert (6c, row h-dangling): ProjectCloner.swift `uniqueDestination`: `isFree(_:)` → `!fm.fileExists(atPath:)`.
    @Test func aDanglingLinkCountsAsTaken() throws {
        let parent = try SixH.scratch("clone")
        defer { try? FileManager.default.removeItem(atPath: parent) }
        try FileManager.default.createSymbolicLink(atPath: parent + "/repo", withDestinationPath: parent + "/missing")
        #expect(ProjectCloner.uniqueDestination(parent: parent, folder: "repo") == parent + "/repo-2")
        try FileManager.default.createDirectory(atPath: parent + "/repo-2", withIntermediateDirectories: false)
        #expect(ProjectCloner.uniqueDestination(parent: parent, folder: "repo") == parent + "/repo-3")
        #expect(ProjectCloner.uniqueDestination(parent: parent, folder: "free") == parent + "/free")
    }
}
#endif
