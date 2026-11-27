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
    static func commitFile(_ name: String, contents: String? = nil, in directory: String) throws -> String {
        try Data((contents ?? "\(name)\n").utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try git(["add", "--", name], in: directory)
        try git(["commit", "-q", "-m", "late " + name], in: directory)
        return try git(["rev-parse", "HEAD"], in: directory).out
    }

    static func tip(_ ref: String, in directory: String) throws -> String {
        try git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    static func isAncestor(_ ancestor: String, of descendant: String, in directory: String) -> Bool {
        (try? git(["merge-base", "--is-ancestor", ancestor, descendant], in: directory, allowFailure: true))?.status == 0
    }

    static func holds(_ ref: String, _ path: String, in directory: String) -> Bool {
        (try? git(["cat-file", "-e", "\(ref):\(path)"], in: directory, allowFailure: true))?.status == 0
    }

    /// Whether `MERGE_HEAD` exists for the checkout at `directory`.
    static func mergeInProgress(in directory: String) -> Bool {
        (try? git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: directory, allowFailure: true))?.status == 0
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
    ) throws -> String {
        let tree = try git(["rev-parse", "--verify", parent + "^{tree}"], in: directory).out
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

/// Captures the commit ids handed to an `onSigned` callback.
private final class SixISigned: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func capture(_ id: String) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    var captured: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

// MARK: - Z6h-2, Z6h-6, Z6h-3: the rebase arm, "signed", the agent's own merge

@Suite("round 6i: the rebase lands the checked tip; only a commit this call made is signed", .hostGitTestTrust, .localGitTransport)
struct HostGitRebaseArmRoundSixITests {
    /// A commit on top of `main`'s tip with the same tree (a child of the target's tip, so the after-rebase rule
    /// `contains(base)` holds for it), made with `commit-tree`; no ref moves.
    private static func childOfMain(in root: String) throws -> String {
        let base = try SixI.tip("main", in: root)
        let tree = try SixI.git(["rev-parse", "--verify", base + "^{tree}"], in: root).out
        return try SixI.git(["commit-tree", tree, "-p", base, "-m", "x on top of the target"], in: root).out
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
        let moved = try Self.childOfMain(in: root)
        let chatRef = "refs/heads/" + wt.branch
        let rebased = SixIBox(), ancestorSeen = SixIBox(), movedBox = SixIBox()
        let hook: @Sendable (String) -> Void = { verb in
            if verb == "rebase" { rebased.set("yes"); return }
            guard rebased.value == "yes" else { return }
            if verb == "merge-base" { ancestorSeen.set("yes"); return }
            guard ancestorSeen.value == "yes", movedBox.first() else { return }
            let ok = (try? SixI.git(["update-ref", chatRef, moved], in: root)) != nil
            movedBox.set(ok ? "yes" : "")
        }
        let result = try? await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
        }
        try #require(movedBox.value == "yes", "the chat's branch was never moved after the check")
        #expect(try SixI.tip("main", in: root) != moved, "the target was brought to the commit the chat was moved to")
        #expect(!SixI.isAncestor(moved, of: "main", in: root))
        if case .clean(_, let landed)? = result {
            #expect(landed != moved)
            #expect(try SixI.tip("main", in: root) == landed)
        }
    }

    /// Z6h-2: the chat's branch is moved to `X` right after the pre-rebase HEAD check (the seam that follows it), before
    /// the rebase runs. The journaled source commit is no longer what the branch names, so the ship is refused BEFORE the
    /// rebase: `HostGitChatBranchMoved` (M91; round 6j, class T: inverted by H3-D196, it was `HostGitUnexpectedHead` with
    /// M17c), no attention record is left (nothing ran: the record was settled as rolled back), and the target did not move.
    /// Before: the moved branch was rebased and landed as if it were the chat's work.
    /// Revert (row i-rebase-src): WorktreeManager.swift `integrate`, `.rebase` arm: the `guard HostPathBytes.same(chatNow,
    /// sourceOID) else { … }` removed.
    @Test func aChatBranchMovedBeforeTheRebaseIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixI.chat(repo, slug: "six-i-before")
        try await SixI.moveMain(repo)
        let root = repo.root
        let moved = try Self.childOfMain(in: root)
        let mainBefore = try SixI.tip("main", in: root)
        let chatRef = "refs/heads/" + wt.branch
        let movedBox = SixIBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.rebase", movedBox.first() else { return }
            let ok = (try? SixI.git(["update-ref", chatRef, moved], in: root)) != nil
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
        #expect(try SixI.tip("main", in: root) == mainBefore, "the target moved")
        #expect(try SixI.tip(chatRef, in: root) == moved, "the chat's branch was rebased")
        // Round 6j (class T, H3-D196): the record is settled as rolled back (a completed record's file is removed), never
        // left as an attention record that blocks the next ship.
        let records = try await SixI.records(kind: GitOperationRecord.integrateKind, in: root)
        #expect(!records.contains { $0.phase == .needsAttention }, "the record: \(records.map(\.phase))")
    }

    /// Z6h-6, the first half of `onlyACommitThisCallMadeIsCalledSigned`: a chat tip that merely LOOKS signed (a `gpgsig`
    /// header) lands by the rebase arm, which creates no commit: no "signed commit" note.
    private static func rebaseArmGivesNoNote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixI.scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let (manager, project, wt) = try await SixI.chat(repo, slug: "six-i-signed-rebase")
        let root = repo.root
        let tip = try SixI.tip("refs/heads/" + wt.branch, in: root)
        let id = try SixI.commitObject(parent: tip, bodyBytes: 0, gpgsig: true, in: root, scratch: scratch)
        try SixI.git(["update-ref", "refs/heads/" + wt.branch, id, tip], in: root)
        #expect(await manager.commitIsSigned(id, in: wt.path), "the header was not recognised")
        let noted = SixISigned()
        let result = try await manager.integrate(
            wt, in: project, into: "main", strategy: .rebase, onSigned: { noted.capture($0) })
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(landed == id)
        #expect(noted.captured.isEmpty, "a commit this call did not create was called signed")
    }

    /// Z6h-6: only a commit this call created is called signed. First half: the rebase arm lands a chat tip that merely
    /// looks signed (a `gpgsig` header): no note. Second half (the positive statement): the squash's own commit, signed by
    /// the host's configuration, DOES give the note, once, with that commit's id (skips that half when the host cannot make
    /// an ssh key or did not sign, as `integrateFiresOnSignedWhenCommitIsSigned` does).
    /// Before: any commit with a `gpgsig` header got the note (`aSignedLookingCommitGivesTheNote` pinned it).
    /// Revert (row i-signed): WorktreeManager.swift `integrate`: `createdByThisCall` removed from the `if let onSigned, …`
    /// line → the first half fails (the rebase arm posts the note for the agent's commit). The reverse edit (`createdByThisCall
    /// = true` removed from the squash arm's `case .committed(let id)`) fails the second half.
    @Test func onlyACommitThisCallMadeIsCalledSigned() async throws {
        try await Self.rebaseArmGivesNoNote()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let project = repo.project()
        let trust = HostGitTrustSnapshot.make(
            projects: [project], controlBase: ProjectCloner.controlBase,
            sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        try await HostGitTrust.$override.withValue(trust) {
            let keyPath = (repo.container as NSString).appendingPathComponent("sign_ed25519")
            let generated = try await GitRunner(executable: "ssh-keygen").run(
                ["-t", "ed25519", "-N", "", "-C", "nucleic-test", "-f", keyPath], in: repo.container)
            guard generated.ok else { return }  // the host cannot generate keys: skip
            let config = (repo.root as NSString).appendingPathComponent(".git/config")
            try await repo.run(["config", "--file", config, "gpg.format", "ssh"])
            try await repo.run(["config", "--file", config, "user.signingkey", keyPath + ".pub"])
            try await repo.run(["config", "--file", config, "commit.gpgsign", "true"])
            try await repo.run(["config", "--file", config, "gpg.ssh.program", "ssh-keygen"])
            let manager = GitWorktreeManager()
            let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "six-i-signed-squash")
            try repo.write("work.txt", "w\n", in: wt.path)
            try await manager.finalize(wt, commit: .auto(message: "work"))
            let noted = SixISigned()
            let result = try await manager.integrate(
                wt, in: project, into: "main", strategy: .squash, onSigned: { noted.capture($0) })
            guard case .clean(_, let landed) = result else {
                Issue.record("expected the ship to land, got \(result)")
                return
            }
            guard await manager.commitIsSigned(landed, in: repo.root) else { return }  // the host did not sign: skip
            #expect(noted.captured == [landed])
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
        _ = try SixI.commitFile("f.txt", contents: "chat f\n", in: chat)
        _ = try SixI.commitFile("h.txt", contents: "chat h\n", in: chat)
        let root = repo.root
        _ = try SixI.commitFile("f.txt", contents: "main f\n", in: root)
        _ = try SixI.commitFile("h.txt", contents: "main h\n", in: root)
        let stopped = try SixI.git(["merge", "main"], in: chat, allowFailure: true)
        try #require(stopped.status != 0 && SixI.mergeInProgress(in: chat), "the agent's merge did not stop")
        try Data("resolved f\n".utf8).write(to: URL(fileURLWithPath: chat + "/f.txt"))
        try SixI.git(["add", "f.txt"], in: chat)
        let unmergedBefore = try SixI.git(["ls-files", "-u"], in: chat).out

        let calls = SixIBox()
        let hook: @Sendable (String) -> Void = { calls.record($0) }
        _ = try? await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
            try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["f.txt"])
        }
        #expect(!calls.recorded.isEmpty, "the update spawned no git call")
        #expect(SixI.mergeInProgress(in: chat), "the agent's merge was ended")
        #expect(!calls.recorded.contains("reset"), "a reset was spawned: \(calls.recorded)")
        #expect(try SixI.git(["show", ":f.txt"], in: chat).out == "resolved f", "the staged resolution was lost")
        #expect(try SixI.git(["ls-files", "-u"], in: chat).out == unmergedBefore, "the unmerged entries changed")
    }

    /// Z6h-3, the `resyncBranch` twin (a PIN: `probe.isSettled` already keeps the resync away from a chat that is
    /// mid-merge, and the new guard is the backstop). The ship's fast-forward is about to run when the agent starts a merge
    /// in the chat's worktree that stops on `f.txt`; the resync then skips (the chat is not settled): `MERGE_HEAD` stays and
    /// no `reset` was spawned.
    @Test func aResyncNeverEndsAnAgentsMerge() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixI.chat(repo, slug: "six-i-resync-merge", file: "f.txt", contents: "chat f\n")
        let root = repo.root
        try SixI.git(["branch", "other", "main"], in: root)
        let otherWork = try SixI.scratch()
        defer { try? FileManager.default.removeItem(atPath: otherWork) }
        try SixI.git(["worktree", "add", "-q", otherWork + "/w", "other"], in: root)
        _ = try SixI.commitFile("f.txt", contents: "other f\n", in: otherWork + "/w")
        let chat = wt.path
        let started = SixIBox()
        let calls = SixIBox()
        let site: @Sendable (String, String) -> Void = { site, _ in
            guard site == "integrate.fastForward", started.first() else { return }
            _ = try? SixI.git(["merge", "other"], in: chat, allowFailure: true)
            started.set(SixI.mergeInProgress(in: chat) ? "yes" : "")
        }
        let verbs: @Sendable (String) -> Void = { calls.record($0) }
        try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(verbs) {
            try await HostGitPlumbingCommit.$testBeforePorcelainHeadCheck.withValue(site) {
                _ = try? await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
            }
        }
        try #require(started.value == "yes", "the agent's merge did not stop")
        #expect(SixI.mergeInProgress(in: chat), "the agent's merge was ended")
        #expect(!calls.recorded.contains("reset"), "a reset was spawned: \(calls.recorded)")
    }
}

// MARK: - Z6h-5: ids passed in

@Suite("round 6i: the resync and the parent update use the commit they were given", .hostGitTestTrust, .localGitTransport)
struct HostGitIdsPassedInRoundSixITests {
    /// Z6h-5: a TAG named like the target branch (`main`, at the pre-ship commit). A name read after the ship resolves the
    /// tag first (MF-Z5), so the old resync merged the pre-ship commit into the chat (a no-op); the chat must receive the
    /// commit the ship landed.
    /// Revert (row i-resync-id): WorktreeManager.swift `resyncBranch`: `let merged = landed` → `let merged = try? await
    /// git.checked(["rev-parse", "--verify", "--end-of-options", "\(target.value)^{commit}"], in: worktree.path)` (the
    /// by-name read; the `guard` takes it as an optional).
    @Test func theResyncMergesTheLandedCommit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, project, wt) = try await SixI.chat(repo, slug: "six-i-resync-id")
        let root = repo.root
        try SixI.git(["tag", "main", try SixI.tip("refs/heads/main", in: root)], in: root)
        let result = try await manager.integrate(wt, in: project, into: "main", strategy: .squash)
        guard case .clean(_, let landed) = result else {
            Issue.record("expected the ship to land, got \(result)")
            return
        }
        #expect(try SixI.tip("refs/heads/main", in: root) == landed)
        #expect(SixI.isAncestor(landed, of: "refs/heads/" + wt.branch, in: root), "the chat was not resynced with the landed commit")
    }

    /// Z6h-5: the trunk's resync merges `shipped`, the promotion commit passed in; a tag named like the base branch (at the
    /// pre-promotion commit) must not decide it.
    /// Revert (row i-trunk-id): NvrsionTrunk.swift `resyncTrunk`: `baseCommit = try Self.operand(shipped)` → `baseCommit =
    /// try await git.checked(["rev-parse", "--verify", "--end-of-options", "\(try Self.operand(base))^{commit}"], in:
    /// trunkPath)`.
    @Test func theTrunkResyncMergesTheShippedCommit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        guard let made = try await SixI.trunk(repo) else { return }
        let root = repo.root
        try SixI.git(["tag", "main", try SixI.tip("refs/heads/main", in: root)], in: root)
        // Round 6j (H3-D213): the suites worker's `checkout --detach` is gone. The holder probe now reads the full symbolic
        // ref, so a held `main` is `main` even with a tag `main` beside it (`aTagNamedLikeTheBranchDoesNotStopAPromotion`
        // proves the probe); the root stays on `main` and this test proves again what it was written for.
        let result = await made.trunk.promote(
            root: root, trunkPath: made.path, trunkBranch: SixI.trunkBranch, base: "main", message: "p")
        guard case .promoted(let promoted) = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        #expect(SixI.isAncestor(promoted, of: "refs/heads/" + SixI.trunkBranch, in: root), "the trunk was not resynced with the promotion")
    }

    /// Z6h-5: the parent update's re-ground diff and blob ids name `parentCommit`, the id read first; a late commit the
    /// agent adds to the parent branch right before the merge changes neither (`m.txt`'s blob is the one `parentCommit`
    /// holds, not the late one).
    /// Revert: WorktreeManager.swift `updateFromParent`: `"\(parentCommit):\(f)"` → `"\(parent):\(f)"`.
    @Test func theParentUpdateDiffUsesTheMergedCommit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let (manager, _, wt) = try await SixI.chat(repo, slug: "six-i-update-id")
        try await SixI.moveMain(repo)
        let root = repo.root
        let parentCommit = try SixI.tip("refs/heads/main", in: root)
        let expectedBlob = try SixI.git(["rev-parse", "--verify", parentCommit + ":m.txt"], in: root).out
        let late = SixIBox()
        let hook: @Sendable (String, String) -> Void = { site, _ in
            guard site == "updateFromParent", late.first() else { return }
            late.set((try? SixI.commitFile("m.txt", contents: "late m\n", in: root)) ?? "")
        }
        let update = try await HostGitPlumbingCommit.$testAfterPorcelainHeadCheck.withValue(hook) {
            try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["m.txt"])
        }
        let lateCommit = try #require(late.value, "the site was never reached")
        try #require(!lateCommit.isEmpty, "the agent's commit could not be made")
        #expect(update.changedFiles == ["m.txt"])
        #expect(update.changedBlobs["m.txt"] == expectedBlob, "the blob is not the merged commit's")
        #expect(!update.diff.contains("late m"), "the diff holds the late commit")
    }
}

// MARK: - X6h-3: explicit limits at the cheap reads

@Suite("round 6i: the cheap reads have small limits", .hostGitTestTrust, .localGitTransport)
struct HostGitCheapReadsRoundSixITests {
    /// X6h-3: `GitOperationReconciler.landed` reads a squash's message with a 1 MiB limit. A commit whose message is 2 MiB
    /// (an agent's) is not this integration's squash (round 6j, H3-D211: the answer is `false`, it no longer throws
    /// `outputTooLarge`); the proof that the limit is there is a record whose message equals the huge one: it would be
    /// this squash if the message were read whole.
    /// Before: the default limit (64 MiB, 256 MiB until this round) read the 2 MiB whole.
    /// Revert (row i-cheap, round 6j): GitOperationJournal.swift `landed`: `, outputLimit: 1 << 20` removed from the `log -1
    /// --format=%B` read → the first `landed(matching, …)` answers true and the test FAILS.
    @Test func theCheapReadsHaveSmallLimits() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixI.scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let root = repo.root
        let parent = try SixI.tip("refs/heads/main", in: root)
        let huge = try SixI.commitObject(parent: parent, bodyBytes: 2 << 20, gpgsig: false, in: root, scratch: scratch)
        let small = try SixI.commitObject(parent: parent, bodyBytes: 0, gpgsig: false, in: root, scratch: scratch)
        let record = SixI.squashRecord(common: root + "/.git", place: root, before: parent)
        let reconciler = GitOperationReconciler(git: GitRunner())

        #expect(try await reconciler.landed(record, head: small, in: root) == false)
        // Round 6j (class T, H3-D211): a read past the limit is now the answer "not this squash" (false), no longer a throw.
        // So the limit is proved by a record whose message IS the huge commit's, whose parent and tree are the squash's:
        // read whole, the commit would be this squash (true); with the 1 MiB limit it is not (false).
        var matching = record
        matching.commitMessage = "6i2 commit\n\n" + String(repeating: String(repeating: "w", count: 63) + "\n", count: (2 << 20) / 64)
        #expect(try await reconciler.landed(matching, head: huge, in: root) == false, "a 2 MiB message was read whole")
        #expect(try await reconciler.landed(record, head: huge, in: root) == false)
    }
}

// MARK: - X-§7a: the pre-land hook's drains

@Suite("round 6i: a pre-land hook's output is bounded", .hostGitTestTrust, .localGitTransport)
struct HostGitPreLandHookRoundSixITests {
    /// X-§7a: a hook that prints 4 MiB and fails is rejected with at most 1 MiB of its output (the rest was read and
    /// discarded); one that prints 4 MiB and passes lets the edit land.
    /// Before: both streams were read to their end into memory.
    /// Revert (row i-hook): NvrsionTrunk.swift `readBounded`: the `if kept.count < wanted { … }` line → `kept.append(piece)`.
    @Test func aPreLandHookThatPrintsTooMuchIsBounded() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        guard let made = try await SixI.trunk(repo) else { return }
        let (trunk, trunkPath) = (made.trunk, made.path)
        let flood = "head -c 4194304 /dev/zero | tr '\\0' 'x'"
        try repo.write("big.txt", "b\n", in: trunkPath)
        let rejected = await trunk.land(
            trunkPath: trunkPath, session: .generate(), paths: ["big.txt"], message: "b", prelandHook: flood + "; exit 1")
        guard case .rejected(let text) = rejected else {
            Issue.record("expected .rejected, got \(rejected)")
            return
        }
        #expect(!text.isEmpty)
        #expect(text.utf8.count <= NvrsionTrunk.prelandOutputLimit, "the hook's output was kept whole: \(text.utf8.count) bytes")
        let passed = await trunk.land(
            trunkPath: trunkPath, session: .generate(), paths: ["big.txt"], message: "b", prelandHook: flood)
        guard case .landed = passed else {
            Issue.record("expected .landed, got \(passed)")
            return
        }
    }

    /// X-§7a, the reader itself: a pipe that receives 3 MiB gives back exactly the first `limit` bytes, and the writer is
    /// never left blocked (it finishes: the reader drained to the end).
    /// Revert: as above.
    @Test func theBoundedReaderKeepsOnlyTheFirstBytes() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let chunk = Data(repeating: 0x61, count: 64 * 1024)
        let done = Task.detached { () -> Bool in
            for _ in 0..<48 { try? writer.write(contentsOf: chunk) }
            try? writer.close()
            return true
        }
        let kept = await Task.detached { NvrsionTrunk.readBounded(pipe.fileHandleForReading, keeping: 1000) }.value
        #expect(kept.count == 1000)
        #expect(kept.allSatisfy { $0 == 0x61 })
        #expect(await done.value)
    }
}

// MARK: - T6h-6, T6h-4: End Rebase's body

/// The 6b-M13 shape inside an agent-writable root `Q` (`<scratch>/q`): a repository `Q/r` on `main` whose chat worktree's
/// `rebase --autostash main` stopped on a conflict in `a.txt`, with `b.txt`'s change held as the autostash.
private struct SixIRebaseFixture {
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
        scratch = try SixI.scratch()
        root = scratch + "/q"
        work = root + "/r"
        chat = work + "/.nucleic/worktrees/chat"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try SixI.git(["init", "-q", "-b", "main", work], in: work)
            try SixI.git(["config", "user.name", "Nucleic Test"], in: work)
            try SixI.git(["config", "user.email", "test@nucleic.invalid"], in: work)
            try SixI.git(["config", "commit.gpgsign", "false"], in: work)
            try Data("base\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data("b\n".utf8).write(to: URL(fileURLWithPath: work + "/b.txt"))
            try SixI.git(["add", "a.txt", "b.txt"], in: work)
            try SixI.git(["commit", "-q", "-m", "initial"], in: work)
            try SixI.git(["worktree", "add", "-q", "-b", "chat", chat], in: work)
            try Data("chat\n".utf8).write(to: URL(fileURLWithPath: chat + "/a.txt"))
            try SixI.git(["commit", "-q", "-am", "chat edit"], in: chat)
            try Data("main\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try SixI.git(["commit", "-q", "-am", "main edit"], in: work)
            try Data("dirty\n".utf8).write(to: URL(fileURLWithPath: chat + "/b.txt"))
            let stopped = try SixI.git(["rebase", "--autostash", "main"], in: chat, allowFailure: true)
            guard stopped.status != 0, SixI.exists(admin + "/rebase-merge") else { throw SixIFailure("the rebase did not stop") }
        } catch {
            try? FileManager.default.removeItem(atPath: scratch)
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: scratch) }

    func trusted<T>(_ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }
}

@Suite("round 6i: End Rebase reports how far it got", .hostGitTestTrust, .localGitTransport)
struct HostGitEndRebaseRoundSixITests {
    /// T6h-6: `rebase --quit` succeeds, then `symbolic-ref` fails (the chat's admin folder is made read-only right before
    /// that call, as a failing disk or an agent would): the call does NOT throw; it returns `.endedHeadNotRestored` with git's
    /// words (no command shown), the rebase is over and its autostash is in the stash list. Skips when run as root (a
    /// read-only folder does not stop root).
    /// Before: the failure was thrown and the caller said "couldn't end the rebase", which was false.
    /// Revert (row i-er-out): HostGitPlumbingCommit.swift `endRebaseKeepingChanges`: the `do { … } catch { return
    /// .endedHeadNotRestored … }` around the `symbolic-ref` → `try await git.checked(["symbolic-ref", "HEAD", "refs/heads/"
    /// + branch], in: cwd)` (thrown again).
    @Test func endRebaseReportsAHeadNotRestored() async throws {
        guard getuid() != 0 else { return }
        let f = try SixIRebaseFixture()
        defer {
            _ = chmod(f.admin, 0o755)
            f.remove()
        }
        let hook: @Sendable (String) -> Void = { verb in
            guard verb == "symbolic-ref" else { return }
            _ = chmod(f.admin, 0o555)
        }
        let outcome = try await f.trusted {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(hook) {
                try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: f.chat, branch: "chat")
            }
        }
        _ = chmod(f.admin, 0o755)
        guard case .endedHeadNotRestored(let reason) = outcome else {
            Issue.record("expected .endedHeadNotRestored, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(!reason.contains("symbolic-ref"), "the reason shows the command: \(reason)")
        #expect(!SixI.exists(f.admin + "/rebase-merge"), "the rebase is still in progress")
        let stashes = try SixI.git(["stash", "list"], in: f.chat).out
        #expect(stashes.split(separator: "\n").count == 1, "stash list: \(stashes)")
    }

    /// T6h-6: a branch name the app cannot use is not an error once the rebase is ended: HEAD stays detached and the
    /// outcome says so.
    @Test func anUnusableBranchNameReportsHeadNotRestored() async throws {
        let f = try SixIRebaseFixture()
        defer { f.remove() }
        let outcome = try await f.trusted {
            try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: f.chat, branch: "/chat")
        }
        guard case .endedHeadNotRestored = outcome else {
            Issue.record("expected .endedHeadNotRestored, got \(outcome)")
            return
        }
        #expect(!SixI.exists(f.admin + "/rebase-merge"), "the rebase is still in progress")
    }

    /// T6h-4: `stoppedRebaseBranch` reads `rebase-merge/head-name` through held descriptors: `refs/heads/chat` for the
    /// stopped rebase; nil once the rebase is over; nil when `rebase-merge` is a link (to a folder of the user's outside
    /// every root, which holds a `head-name` of its own).
    /// PIN (nothing in the old code did this; its revert is the helper not existing).
    @Test func stoppedRebaseBranchReadsHeadName() async throws {
        let f = try SixIRebaseFixture()
        defer { f.remove() }
        let found = try await f.trusted { HostGitPlumbingCommit.stoppedRebaseBranch(workTree: f.chat) }
        #expect(found == "refs/heads/chat")

        // A link at `rebase-merge` (set up on the main checkout, whose admin folder is the common directory).
        let outside = f.scratch + "/outside"
        try FileManager.default.createDirectory(atPath: outside + "/state", withIntermediateDirectories: true)
        try Data("refs/heads/forged\n".utf8).write(to: URL(fileURLWithPath: outside + "/state/head-name"))
        try FileManager.default.createSymbolicLink(atPath: f.common + "/rebase-merge", withDestinationPath: outside + "/state")
        let linked = try await f.trusted { HostGitPlumbingCommit.stoppedRebaseBranch(workTree: f.work) }
        #expect(linked == nil)
        try FileManager.default.removeItem(atPath: f.common + "/rebase-merge")

        _ = try await f.trusted {
            try await HostGitPlumbingCommit.endRebaseKeepingChanges(git: GitRunner(), in: f.chat, branch: "chat")
        }
        let after = try await f.trusted { HostGitPlumbingCommit.stoppedRebaseBranch(workTree: f.chat) }
        #expect(after == nil)
    }
}

// MARK: - K-7, T6h-10: the trunk summary and the trashed `.nucleic`

@Suite("round 6i: the trunk summary and the shared folder", .hostGitTestTrust, .localGitTransport)
struct HostGitTrunkSummaryRoundSixITests {
    /// A project folder `W` inside the agent-writable root (`<scratch>/w`), and a folder of the user's outside every root.
    private struct Layout {
        let scratch: String
        let work: String
        let outside: String
        var trust: HostGitTrustSnapshot {
            HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [work], exemptCommonDirectories: [])
        }
        var trunkPath: String { work + "/.nucleic/trunk" }

        init() throws {
            scratch = try SixI.scratch()
            work = scratch + "/w"
            outside = scratch + "/outside"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(atPath: scratch) }
    }

    /// K-7: `W/.nucleic` is a link to a folder of the user's. Recording a summary writes nothing there; a `trunk-summary`
    /// planted there reads as no summary; clearing the summary removes nothing there. With `.nucleic` a real folder the
    /// summary round-trips and a blank one removes it (the positive control).
    /// Revert (row k-summary): NvrsionTrunk.swift `recordChangeSummary`: the held-folder body → `try? trimmed.write(toFile:
    /// path, atomically: true, encoding: .utf8)` with `path` = `summaryFilePath(trunkPath:)` (and `changeSummary` back to
    /// `String(contentsOfFile:)`): the write lands in the folder behind the link.
    @Test func theTrunkSummaryNeverFollowsALinkedNucleicFolder() async throws {
        let layout = try Layout()
        defer { layout.remove() }
        try FileManager.default.createSymbolicLink(atPath: layout.work + "/.nucleic", withDestinationPath: layout.outside)
        let trunk = NvrsionTrunk()
        try await HostGitTrust.$override.withValue(layout.trust) {
            await trunk.recordChangeSummary(trunkPath: layout.trunkPath, "a summary")
            #expect(SixI.entries(layout.outside).isEmpty, "the summary was written through the link: \(SixI.entries(layout.outside))")

            try Data("planted\n".utf8).write(to: URL(fileURLWithPath: layout.outside + "/trunk-summary"))
            #expect(await trunk.changeSummary(trunkPath: layout.trunkPath) == "", "a summary behind the link was read")
            await trunk.recordChangeSummary(trunkPath: layout.trunkPath, "")
            #expect(SixI.read(layout.outside + "/trunk-summary") == "planted\n", "the file behind the link was removed")
        }

        // Positive control: the link is replaced by a real folder.
        try FileManager.default.removeItem(atPath: layout.work + "/.nucleic")
        try FileManager.default.createDirectory(atPath: layout.work + "/.nucleic", withIntermediateDirectories: true)
        try await HostGitTrust.$override.withValue(layout.trust) {
            await trunk.recordChangeSummary(trunkPath: layout.trunkPath, "  kept summary \n")
            #expect(SixI.read(layout.work + "/.nucleic/trunk-summary") == "kept summary")
            #expect(await trunk.changeSummary(trunkPath: layout.trunkPath) == "kept summary")
            await trunk.recordChangeSummary(trunkPath: layout.trunkPath, " \n")
            #expect(!SixI.exists(layout.work + "/.nucleic/trunk-summary"), "a blank summary did not clear it")
            #expect(await trunk.changeSummary(trunkPath: layout.trunkPath) == "")
        }
    }

    /// K-7 (PIN): a FIFO at `trunk-summary` reads as no summary and does not block. A watchdog opens the FIFO if the read
    /// blocks (so the test cannot hang); it must not have been needed.
    @Test func aFifoTrunkSummaryReadsAsEmpty() async throws {
        let layout = try Layout()
        defer { layout.remove() }
        try FileManager.default.createDirectory(atPath: layout.work + "/.nucleic", withIntermediateDirectories: true)
        let fifo = layout.work + "/.nucleic/trunk-summary"
        try #require(mkfifo(fifo, 0o600) == 0, "mkfifo failed")
        let needed = SixIBox()
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            needed.set("yes")
            let descriptor = open(fifo, O_RDWR | O_NONBLOCK)
            if descriptor >= 0 { _ = close(descriptor) }
        }
        let trunk = NvrsionTrunk()
        let text = await HostGitTrust.$override.withValue(layout.trust) {
            await trunk.changeSummary(trunkPath: layout.trunkPath)
        }
        watchdog.cancel()
        #expect(text == "")
        #expect(needed.value == nil, "reading the FIFO blocked until the watchdog opened it")
    }

    /// T6h-10 (PIN; the promise of M29 `.trunk`): `W/.nucleic` is a link to a folder of the user's; set-up refuses. After the
    /// link is removed (as Finder's Trash does) the same set-up succeeds and makes `W/.nucleic` a REAL folder itself.
    @Test func aTrashedNucleicLinkIsMadeAgainBySetUp() async throws {
        let layout = try Layout()
        defer { layout.remove() }
        try FileManager.default.createSymbolicLink(atPath: layout.work + "/.nucleic", withDestinationPath: layout.outside)
        try HostGitTrust.$override.withValue(layout.trust) {
            #expect(throws: (any Error).self) { try WorktreeFolders.prepare(layout.trunkPath) }
            try FileManager.default.removeItem(atPath: layout.work + "/.nucleic")
            try WorktreeFolders.prepare(layout.trunkPath)
        }
        var info = stat()
        #expect(lstat(layout.work + "/.nucleic", &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR, ".nucleic is not a real folder")
        #expect(SixI.entries(layout.outside).isEmpty, "set-up wrote behind the old link")
    }
}
#endif
