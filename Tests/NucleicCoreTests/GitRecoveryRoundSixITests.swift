// H3 landing 1, round 6i (writer 6i-W4, `.orchestra-notes/h3-6i-plan.md` section 4, 6i-W4; reviews T6h-4, T6h-6, T6h-12,
// T6h-13, T6h-15): End Rebase's target and click-time checks, its outcomes, the recovery list's summaries and the removal of
// settled items.
//
// - H3-D180: End Rebase acts only in a worktree the app's OWN database records as a chat's (its project, its branch),
//   never the project's own folder; at the click `rebase-merge/head-name` must still name the item's branch; a missing or
//   unusable branch refuses first; each partial outcome has its true text.
// - H3-D186: after a listing of a repository's unfinished records, an item of that repository that is no longer there
//   leaves the list, except End Rebase, deferred, unreadable and branch items.
// - T6h-12: the End Rebase row's own short summary; a deferred rebase record says "rebase", not "merge".
//
// Real git in throwaway repositories (plain git for the set-up, bounded: 30 s, then killed). Every store test carries
// `.hostGitTestTrust` (an isolated data root, a home that is not the developer's) and injects its trust snapshot with
// `HostGitTrust.$override`. Temporary folders: `nucleic-tests-6i4-…` only, removed in `defer`. POSIX and DEBUG only
// (task-local seams). Each test's comment names the one-edit revert that makes it fail (the plan's section 6i proof rows
// i-er-target, i-er-click, i-er-nobranch, i-er-ack, i-settled, i-row).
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

private struct W6IFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Lines a `@Sendable` seam records and the test reads (the seam must have been reached, or a pass proves nothing).
private final class W6IBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func add(_ line: String) {
        lock.lock()
        stored.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private enum W6IGit {
    static let identity = [
        "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
    ]

    /// Plain git (never the app's runner), a fixed identity, no system or global config, no editor. Bounded: killed after
    /// 30 seconds. Returns the status and the trimmed stdout; throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    static func run(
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
            .appendingPathComponent("nucleic-tests-6i4-out-\(UUID().uuidString)")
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
            throw W6IFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw W6IFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The integration record the app writes (a rebase), with real paths.
private enum W6IRecords {
    static let object = String(repeating: "a", count: 40)

    static func integrate(
        common: String, target: String, source: String, sourceGitDir: String = "", branch: String,
        strategy: String = "rebase", phase: GitOperationRecord.Phase, attention: String? = nil,
        retainedReason: String? = nil, acknowledged: Bool = false, operationID: String? = nil
    ) -> GitOperationRecord {
        let op = operationID ?? GitOperationJournal.newOperationID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let targetPlace = GitOperationSafety.CheckoutIdentity(worktreePath: target, gitDir: "", commonDir: common)
        let sourcePlace = GitOperationSafety.CheckoutIdentity(
            worktreePath: source, gitDir: sourceGitDir, commonDir: common)
        return GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: op,
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now, owner: .current, commonDir: common,
            target: .init(checkout: targetPlace, ref: "main", oidBefore: object, originalBranch: nil, originalHeadOID: nil),
            source: .init(checkout: sourcePlace, branch: branch, oid: object),
            strategy: strategy, commitMessage: "",
            stash: retainedReason.map {
                GitOperationRecord.StashState(
                    label: "nucleic-autoship \(op): set aside", baseOID: object, oid: object, recoveryRef: nil,
                    expectedTree: nil, applyHeadOID: nil, retainedReason: $0)
            },
            resultOID: nil, resync: nil, phase: phase, outcome: nil,
            attention: attention.map { GitOperationRecord.Attention(reason: $0, phase: phase) },
            acknowledgedAt: acknowledged ? now : nil, history: [])
    }
}

/// A repository `q/r` (on `main`: `a.txt` "base", `b.txt` "b") inside the agent-writable root `q` of a scratch folder named
/// `nucleic-tests-6i4-…`. Every path is canonical.
@MainActor
private struct W6IFixture {
    let scratch: String
    let root: String
    let work: String

    var common: String { work + "/.git" }
    var journal: GitOperationJournal { GitOperationJournal(commonDir: common) }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var rebaseReason: String { HostGitAutostashKept(verb: "rebase").recoveryReason }

    init() throws {
        let tag = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6i4-\(tag)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = W6IGit.canonical(raw)
        root = scratch + "/q"
        work = root + "/r"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try W6IGit.run(["init", "-q", "-b", "main", work], in: work)
            try W6IGit.run(["config", "user.name", "Nucleic Test"], in: work)
            try W6IGit.run(["config", "user.email", "test@nucleic.invalid"], in: work)
            try W6IGit.run(["config", "commit.gpgsign", "false"], in: work)
            try Data("base\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data("b\n".utf8).write(to: URL(fileURLWithPath: work + "/b.txt"))
            try W6IGit.run(["add", "a.txt", "b.txt"], in: work)
            try W6IGit.run(["commit", "-q", "-m", "initial"], in: work)
        } catch {
            try? FileManager.default.removeItem(atPath: scratch)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// `body` with this fixture's repository inside an agent-writable root (not exempt) for the current task.
    func trusted<T>(_ body: () async throws -> T) async throws -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    func makeStore() throws -> AppStore {
        AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: scratch + "/transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
    }

    /// Records, in the store's database, the project whose root is this fixture's main checkout and (when `worktree` is
    /// given) a chat of it working in `worktree` on `branch`.
    func record(in store: AppStore, chatWorktree worktree: String?, branch: String) async throws {
        let moment = Date(timeIntervalSince1970: 1_700_000_000)
        let project = Project(name: "6i4 project", rootPath: work, defaultBranch: "main", createdAt: moment)
        try await store.database.saveProject(project)
        guard let worktree else { return }
        try await store.database.saveSession(Session(
            id: SessionID(rawValue: "6i4-chat-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project.id,
            backend: .claudeCode, title: "6i4 chat", worktreePath: worktree, branch: branch,
            transcriptPath: scratch + "/6i4-chat.jsonl", createdAt: moment, updatedAt: moment))
    }

    func plant(_ record: GitOperationRecord) throws {
        try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        try GitOperationJournal.encode(record).write(
            to: URL(fileURLWithPath: journal.directory + "/\(record.operationID).json"))
    }

    /// A chat worktree `<work>/.nucleic/worktrees/chat` (branch `chat`) whose `rebase --autostash main` stopped on a
    /// conflict in `a.txt`, with the change to `b.txt` held as the rebase's autostash; and its admin directory.
    func stoppedRebase() throws -> (chat: String, admin: String) {
        let chat = work + "/.nucleic/worktrees/chat"
        try W6IGit.run(["worktree", "add", "-q", "-b", "chat", chat], in: work)
        try Data("chat\n".utf8).write(to: URL(fileURLWithPath: chat + "/a.txt"))
        try W6IGit.run(["commit", "-q", "-am", "chat edit"], in: chat)
        try Data("main\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
        try W6IGit.run(["commit", "-q", "-am", "main edit"], in: work)
        try Data("dirty\n".utf8).write(to: URL(fileURLWithPath: chat + "/b.txt"))
        let stopped = try W6IGit.run(["rebase", "--autostash", "main"], in: chat, allowFailure: true)
        guard stopped.status != 0 else { throw W6IFailure("the rebase did not stop") }
        let admin = common + "/worktrees/chat"
        guard W6IGit.exists(admin + "/rebase-merge/autostash") else { throw W6IFailure("the rebase holds no autostash") }
        return (chat, admin)
    }

    /// The project's OWN checkout (`work`, on branch `side`) with a `rebase --autostash main` stopped in it, the change to
    /// `b.txt` held as the autostash; its git directory is the common directory.
    func stoppedRebaseInTheProjectsOwnFolder() throws {
        try W6IGit.run(["branch", "side"], in: work)
        try W6IGit.run(["checkout", "-q", "side"], in: work)
        try Data("side\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
        try W6IGit.run(["commit", "-q", "-am", "side edit"], in: work)
        try W6IGit.run(["checkout", "-q", "main"], in: work)
        try Data("main\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
        try W6IGit.run(["commit", "-q", "-am", "main edit"], in: work)
        try W6IGit.run(["checkout", "-q", "side"], in: work)
        try Data("dirty\n".utf8).write(to: URL(fileURLWithPath: work + "/b.txt"))
        let stopped = try W6IGit.run(["rebase", "--autostash", "main"], in: work, allowFailure: true)
        guard stopped.status != 0 else { throw W6IFailure("the rebase did not stop") }
        guard W6IGit.exists(common + "/rebase-merge/autostash") else { throw W6IFailure("the rebase holds no autostash") }
    }

    /// The End Rebase item launch recovery lists for a stopped rebase of `branch` in `source` (the app's own reason), and
    /// its record.
    func rebaseItem(
        source: String, sourceGitDir: String, branch: String
    ) throws -> (item: GitRecoveryItem, record: GitOperationRecord) {
        let record = W6IRecords.integrate(
            common: common, target: work, source: source, sourceGitDir: sourceGitDir, branch: branch,
            phase: .integrating)
        // The launch scan names the repository by `GitOperationSafety.identity(of:).commonDir`, i.e. `canonicalPath`
        // (`resolvingSymlinksInPath`: no `/private`), which is what End Rebase's identity check compares it with; `common`
        // is the `realpath` spelling (`/private/var/…` on macOS).
        let item = try #require(GitRecoveryScanner.item(
            for: .deferred(record, rebaseReason), repository: GitOperationSafety.canonicalPath(common)))
        #expect(item.endsRebase)
        return (item, record)
    }
}

/// The first words of M75 (everything before the reason), to say "this is M75" without copying the text.
private func w6iHeadNotRestoredLead() -> String {
    HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "REASON-6I4").components(separatedBy: "REASON-6I4")[0]
}

// MARK: - End Rebase through the store (H3-D180)

@MainActor
@Suite("round 6i (W4): End Rebase's checks and outcomes", .serialized, .isolatedContainerSettings)
struct GitRecoveryEndRebaseChecksRoundSixITests {
    /// T6h-4. The record the list was made from is the agent's to write, so the folder it names is acted on only when the
    /// app's own database records it as a chat's worktree. Here the record's source checkout is the project's OWN folder
    /// (same repository, a real stopped rebase of `side` in it): with no chat recorded, and with a chat recorded whose
    /// worktree IS the project's folder (the project's own checkout is no chat's worktree), End Rebase answers false with
    /// M74 and touches nothing: `rebase-merge` is still there, HEAD names the same commit, the item stays.
    /// FAILS with the guard removed: `endGitRecoveryRebase` ends the rebase in the project's folder (its checks that remain
    /// (same repository, `head-name` = `refs/heads/side`) all pass).
    /// Revert (row i-er-target): AppStore+GitRecovery.swift, `endGitRecoveryRebase`: delete the `guard await
    /// endRebaseTarget(for: item) != nil else { … }` block.
    @Test(.hostGitTestTrust) func endRebaseActsOnlyInARecordedChatWorktree() async throws {
        for recordedAtTheProjectsFolder in [false, true] {
            let f = try W6IFixture()
            defer { f.remove() }
            try f.stoppedRebaseInTheProjectsOwnFolder()
            let (item, record) = try f.rebaseItem(source: f.work, sourceGitDir: f.common, branch: "side")
            try f.plant(record)
            let store = try f.makeStore()
            try await f.record(in: store, chatWorktree: recordedAtTheProjectsFolder ? f.work : nil, branch: "side")
            store.gitRecovery.items = [item]
            store.lastError = nil
            let head = try W6IGit.run(["rev-parse", "HEAD"], in: f.work).out
            let box = W6IBox()
            let watch: @Sendable (String) -> Void = { box.add($0) }

            let ended = try await f.trusted {
                await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(watch) {
                    await store.endGitRecoveryRebase(item.id)
                }
            }

            let label = recordedAtTheProjectsFolder ? "chat recorded at the project's folder" : "no chat recorded"
            #expect(!ended, "\(label)")
            #expect(store.lastError == HostGitRecoveryTexts.endRebaseRefusedText, "\(label): \(store.lastError ?? "nil")")
            #expect(W6IGit.exists(f.common + "/rebase-merge"), "\(label): the project's rebase was ended")
            #expect(try W6IGit.run(["rev-parse", "HEAD"], in: f.work).out == head, "\(label)")
            #expect(store.gitRecovery.items.map(\.id) == [item.id], "\(label)")
            #expect(!box.lines.contains("rebase") && !box.lines.contains("symbolic-ref"), "\(label): \(box.lines)")
        }
    }

    /// T6h-4. At the click `rebase-merge/head-name` must still name the item's branch: the recorded chat's rebase here was
    /// replaced (an agent's own rebase of ANOTHER branch: `head-name` is `refs/heads/other`). End Rebase answers false with
    /// M74, no `rebase` or `symbolic-ref` is spawned, the rebase is still in progress and the item stays.
    /// FAILS without the check: `rebase --quit` runs and the chat's HEAD is pointed at `refs/heads/chat`.
    /// Revert (row i-er-click): AppStore+GitRecovery.swift, `endGitRecoveryRebase`: delete the `guard
    /// HostPathBytes.same(HostGitPlumbingCommit.stoppedRebaseBranch(workTree: checkout), "refs/heads/" + branch) else
    /// { … }` block.
    @Test(.hostGitTestTrust) func endRebaseChecksTheBranchAtTheClick() async throws {
        let f = try W6IFixture()
        defer { f.remove() }
        let (chat, admin) = try f.stoppedRebase()
        let (item, record) = try f.rebaseItem(source: chat, sourceGitDir: admin, branch: "chat")
        try f.plant(record)
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: chat, branch: "chat")
        store.gitRecovery.items = [item]
        store.lastError = nil
        try Data("refs/heads/other\n".utf8).write(to: URL(fileURLWithPath: admin + "/rebase-merge/head-name"))
        let box = W6IBox()
        let watch: @Sendable (String) -> Void = { box.add($0) }

        let ended = try await f.trusted {
            await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(watch) {
                await store.endGitRecoveryRebase(item.id)
            }
        }

        #expect(!ended)
        #expect(store.lastError == HostGitRecoveryTexts.endRebaseRefusedText, "\(store.lastError ?? "nil")")
        #expect(W6IGit.exists(admin + "/rebase-merge"), "the replaced rebase was ended")
        #expect(!box.lines.contains("rebase") && !box.lines.contains("symbolic-ref"), "\(box.lines)")
        #expect(try W6IGit.run(["symbolic-ref", "-q", "HEAD"], in: chat, allowFailure: true).status != 0,
                "HEAD was pointed at a branch")
        #expect(store.gitRecovery.items.map(\.id) == [item.id])
    }

    /// T6h-6. An item that names no branch (or one git would not take) is refused BEFORE anything runs, with M77: ending
    /// the rebase would leave the folder on no branch. No process is spawned at all (not even the repository look-up), the
    /// rebase is still in progress, the item stays.
    /// FAILS without the first guard: the unusable branch falls to the target check and the text is M74, not M77.
    /// Revert (row i-er-nobranch): AppStore+GitRecovery.swift, `endGitRecoveryRebase`: delete the `guard let branch =
    /// item.sourceBranch, GitOperationRecordCheck.isBranchName(branch) else { … }` block (and read the branch where it is
    /// used with `item.sourceBranch ?? ""`).
    @Test(.hostGitTestTrust) func aMissingBranchRefusesBeforeAnythingRuns() async throws {
        for branch in [nil, "a b", "-x", ""] as [String?] {
            let f = try W6IFixture()
            defer { f.remove() }
            let (chat, admin) = try f.stoppedRebase()
            let made = try f.rebaseItem(source: chat, sourceGitDir: admin, branch: "chat")
            var item = made.item
            try f.plant(made.record)
            item.sourceBranch = branch
            let store = try f.makeStore()
            try await f.record(in: store, chatWorktree: chat, branch: "chat")
            store.gitRecovery.items = [item]
            store.lastError = nil
            let box = W6IBox()
            let watch: @Sendable (String) -> Void = { box.add($0) }

            let ended = try await f.trusted {
                await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(watch) {
                    await store.endGitRecoveryRebase(item.id)
                }
            }

            let label = "branch \(branch.map { "“\($0)”" } ?? "nil")"
            #expect(!ended, "\(label)")
            #expect(store.lastError == HostGitRecoveryTexts.endRebaseNoBranchText, "\(label): \(store.lastError ?? "nil")")
            #expect(box.lines.isEmpty, "\(label): spawned \(box.lines)")
            #expect(W6IGit.exists(admin + "/rebase-merge"), "\(label): the rebase was ended")
            #expect(store.gitRecovery.items.map(\.id) == [item.id], "\(label)")
        }
    }

    /// T6h-6. The rebase ended but pointing HEAD back at the branch failed (the seam: a `HEAD.lock` appears in the chat's
    /// git folder right before `symbolic-ref` spawns, so git refuses it): the truth is said, M75 (the rebase ended; the
    /// folder is not back on its branch), not "couldn't end the rebase". The action answers true, the item left the list
    /// (the record is acknowledged), `rebase-merge` is gone, the autostash is in the stash list, HEAD is still detached.
    /// FAILS with the old behaviour (the `symbolic-ref` failure thrown out of `endRebaseKeepingChanges`): `lastError` is
    /// the "couldn't end the rebase" text, the answer false, the item still listed.
    /// Revert (6i-W2's row i-er-out): HostGitPlumbingCommit.swift `endRebaseKeepingChanges`: the `symbolic-ref` failure
    /// thrown again instead of returned as `.endedHeadNotRestored`.
    @Test(.hostGitTestTrust) func aHeadNotRestoredIsSaidTruthfully() async throws {
        let f = try W6IFixture()
        defer { f.remove() }
        let (chat, admin) = try f.stoppedRebase()
        let (item, record) = try f.rebaseItem(source: chat, sourceGitDir: admin, branch: "chat")
        try f.plant(record)
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: chat, branch: "chat")
        store.gitRecovery.items = [item]
        store.lastError = nil
        let box = W6IBox()
        let lockHead: @Sendable (String) -> Void = { verb in
            box.add(verb)
            if verb == "symbolic-ref" { FileManager.default.createFile(atPath: admin + "/HEAD.lock", contents: Data()) }
        }

        let ended = try await f.trusted {
            await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(lockHead) {
                await store.endGitRecoveryRebase(item.id)
            }
        }

        #expect(box.lines.contains("symbolic-ref"), "the seam was not reached: \(box.lines)")
        #expect(ended)
        let message = try #require(store.lastError)
        #expect(message.hasPrefix(w6iHeadNotRestoredLead()), "\(message)")
        #expect(!message.contains("couldn't end the rebase"), "\(message)")
        #expect(store.gitRecovery.items.isEmpty, "the item is still listed")
        #expect(!W6IGit.exists(admin + "/rebase-merge"), "the rebase is still in progress")
        #expect(try W6IGit.run(["stash", "list"], in: chat).out.split(separator: "\n").count == 1)
        #expect(try W6IGit.run(["symbolic-ref", "-q", "HEAD"], in: chat, allowFailure: true).status != 0)
    }

    /// T6h-6. The rebase ended but the record could not be acknowledged (a live process holds its lease: the seam is a lease
    /// this test holds): M76, the action answers true (the rebase is over), the item STAYS (Acknowledge is still offered)
    /// but End Rebase leaves its row, since no rebase is left to end.
    /// FAILS without `endsRebase = false`: the row still offers End Rebase for a rebase that is gone.
    /// Revert (row i-er-ack): AppStore+GitRecovery.swift, `endGitRecoveryRebase`: delete `if let unacknowledged {
    /// gitRecovery.items[unacknowledged].endsRebase = false }`.
    @Test(.hostGitTestTrust) func anEndedButUnacknowledgedItemLosesEndRebase() async throws {
        let f = try W6IFixture()
        defer { f.remove() }
        let (chat, admin) = try f.stoppedRebase()
        let (item, record) = try f.rebaseItem(source: chat, sourceGitDir: admin, branch: "chat")
        try f.plant(record)
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: chat, branch: "chat")
        store.gitRecovery.items = [item]
        store.lastError = nil

        let ended = try await f.trusted { () async throws -> Bool in
            let held = try #require(try f.journal.claim(record.operationID), "the test could not hold the lease")
            defer { held.finish() }
            return await store.endGitRecoveryRebase(item.id)
        }

        #expect(ended)
        #expect(store.lastError == HostGitRecoveryTexts.endRebaseNotAcknowledgedText, "\(store.lastError ?? "nil")")
        #expect(!W6IGit.exists(admin + "/rebase-merge"), "the rebase is still in progress")
        #expect(store.gitRecovery.items.map(\.id) == [item.id])
        let listed = try #require(store.gitRecovery.items.first)
        #expect(!listed.endsRebase)
        let projects = [GitRecoveryProject(name: "App", rootPath: f.work)]
        let row = try #require(GitRecoveryPresentation.rows(items: [listed], projects: projects).first)
        #expect(row.endRebaseTitle == nil)
        #expect(row.actions == [.acknowledge(title: GitRecoveryPresentation.acknowledgeTitle)])
    }
}

// MARK: - The target, the list's withdrawal of End Rebase (H3-D180)

@MainActor
@Suite("round 6i (W4): which chat End Rebase belongs to", .serialized, .isolatedContainerSettings)
struct GitRecoveryEndRebaseTargetRoundSixITests {
    private let moment = Date(timeIntervalSince1970: 1_700_000_000)

    private func session(
        _ project: Project, worktree: String?, branch: String?, title: String = "the chat"
    ) -> Session {
        Session(
            id: SessionID(rawValue: "6i4-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project.id,
            backend: .claudeCode, title: title, worktreePath: worktree, branch: branch,
            transcriptPath: "/nucleic-tests-6i4/none.jsonl", createdAt: moment, updatedAt: moment)
    }

    private func item(folder: String?, branch: String?, kind: GitRecoveryItem.Kind = .needsDecision, ends: Bool = true)
        -> GitRecoveryItem
    {
        var made = GitRecoveryItem(
            id: "gop-6i4", kind: kind, repository: "/nucleic-tests-6i4/p/.git", checkoutPath: folder, targetRef: "main",
            sourceBranch: branch, summary: "x", stashOID: nil, recoveryRef: nil)
        made.endsRebase = ends
        return made
    }

    /// The pure rule behind `endRebaseTarget`: the chat is the session whose worktree is the item's folder (by bytes, or
    /// the same folder through a link: the item's path comes from git, resolved) AND whose branch is the item's branch, in
    /// a project the database knows, and whose folder is not that project's own root or trunk. The answer carries the
    /// chat's raw title and (round 6j, H3-D195) the SESSION's recorded worktree path, not the item's folder. Nothing else
    /// answers: not another branch, another folder, a session with no
    /// worktree, a project the database does not know, an item that is not an End Rebase item, or one with no usable
    /// branch.
    /// Revert: AppStore+GitRecovery.swift, `endRebaseTarget(of:sessions:projects:)`: delete the `HostPathBytes.same(
    /// sessionBranch, branch)` operand (the other-branch case answers) or the `own.contains` line (the root case answers).
    @Test func theTargetIsTheRecordedChatAndNothingElse() throws {
        let tag = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let scratch = W6IGit.canonical(
            FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6i4-\(tag)").path)
        try FileManager.default.createDirectory(atPath: scratch + "/p/wt", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let project = Project(name: "P", rootPath: scratch + "/p", defaultBranch: "main", createdAt: moment)
        let folder = scratch + "/p/wt"
        let link = scratch + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)

        let chat = session(project, worktree: folder, branch: "chat", title: "Fix the “thing”\n")
        let found = AppStore.endRebaseTarget(
            of: item(folder: folder, branch: "chat"), sessions: [chat], projects: [project])
        #expect(found?.chatTitle == "Fix the “thing”\n" && found?.folder == folder)

        // The same folder spelled through a link, on either side, FINDS the chat; the answer's folder is always the
        // SESSION's recorded path, byte for byte, never the item's spelling. Round 6j (class T, inverted by H3-D195, Z6i-1):
        // 6i expected the item's folder here, which let git run in whatever folder the (agent-written) record named.
        let throughTheLink = session(project, worktree: link, branch: "chat")
        let sessionSideLink = AppStore.endRebaseTarget(
            of: item(folder: folder, branch: "chat"), sessions: [throughTheLink], projects: [project])
        #expect(sessionSideLink?.folder == throughTheLink.worktreePath && sessionSideLink?.folder == link)
        let itemSideLink = AppStore.endRebaseTarget(
            of: item(folder: link, branch: "chat"), sessions: [chat], projects: [project])
        #expect(itemSideLink?.folder == chat.worktreePath && itemSideLink?.folder == folder)

        func none(_ sessions: [Session], _ item: GitRecoveryItem, projects: [Project]? = nil, why: String) {
            #expect(AppStore.endRebaseTarget(of: item, sessions: sessions, projects: projects ?? [project]) == nil, "\(why)")
        }
        none([session(project, worktree: folder, branch: "other")], item(folder: folder, branch: "chat"), why: "another branch")
        none([session(project, worktree: scratch + "/p/other", branch: "chat")], item(folder: folder, branch: "chat"),
             why: "another folder")
        none([session(project, worktree: nil, branch: "chat")], item(folder: folder, branch: "chat"), why: "no worktree")
        none([session(project, worktree: folder, branch: nil)], item(folder: folder, branch: "chat"), why: "no branch")
        none([chat], item(folder: folder, branch: "chat"), projects: [], why: "a project the database does not know")
        none([chat], item(folder: folder, branch: "chat", ends: false), why: "not an End Rebase item")
        none([chat], item(folder: folder, branch: "chat", kind: .stashRetained), why: "not a needs-decision item")
        none([chat], item(folder: folder, branch: nil), why: "no branch on the item")
        none([chat], item(folder: folder, branch: "a b"), why: "an unusable branch on the item")
        none([chat], item(folder: nil, branch: "chat"), why: "no folder")
        none([chat], item(folder: "", branch: "chat"), why: "an empty folder")
        // The project's own checkout and its trunk are no chat's worktree, even when a session names them.
        none([session(project, worktree: project.rootPath, branch: "chat")],
             item(folder: project.rootPath, branch: "chat"), why: "the project's own root")
        none([session(project, worktree: project.resolvedTrunkPath, branch: "chat")],
             item(folder: project.resolvedTrunkPath, branch: "chat"), why: "the project's trunk")
    }

    /// H3-D180 (the list half; M90). When items are listed, an End Rebase item with no recorded chat loses End Rebase
    /// (`endsRebase` false) and says so with M90; an End Rebase item whose chat is recorded, and every other item, is left
    /// exactly as it is. Reached by launch recovery and by the refresh.
    /// FAILS without the withdrawal: the row still offers End Rebase for a folder no chat is recorded in.
    /// Revert: AppStore+GitRecovery.swift, `withEndRebaseOffersChecked`: delete `plain.endsRebase = false`.
    @Test(.hostGitTestTrust) func anEndRebaseItemWithNoRecordedChatLosesEndRebase() async throws {
        let f = try W6IFixture()
        defer { f.remove() }
        let chat = f.work + "/.nucleic/worktrees/chat"
        let known = try f.rebaseItem(source: chat, sourceGitDir: "", branch: "chat").item
        let unknown = try f.rebaseItem(source: f.work + "/.nucleic/worktrees/stranger", sourceGitDir: "", branch: "stranger").item
        var plain = known
        plain.endsRebase = false
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: chat, branch: "chat")

        let checked = await store.withEndRebaseOffersChecked([known, unknown, plain])

        #expect(checked.count == 3)
        #expect(checked[0] == known, "an item whose chat is recorded was changed")
        #expect(checked[1].endsRebase == false)
        #expect(checked[1].summary == HostGitRecoveryTexts.endRebaseNoChatSummary(source: "stranger"))
        #expect(checked[1].id == unknown.id && checked[1].checkoutPath == unknown.checkoutPath)
        #expect(checked[2] == plain)
        let projects = [GitRecoveryProject(name: "App", rootPath: f.work)]
        let row = try #require(GitRecoveryPresentation.rows(items: [checked[1]], projects: projects).first)
        #expect(row.endRebaseTitle == nil)
        #expect(row.actions == [.acknowledge(title: GitRecoveryPresentation.acknowledgeTitle)])
        // Nothing to check: the list is returned as it is.
        #expect(await store.withEndRebaseOffersChecked([plain]) == [plain])
    }
}

// MARK: - The rows' summaries (T6h-12, T6h-25)

@Suite("round 6i (W4): the End Rebase row")
struct GitRecoveryEndRebaseRowRoundSixITests {
    private let common = "/nucleic-tests-6i4/p/.git"

    private func record(branch: String, strategy: String) -> GitOperationRecord {
        W6IRecords.integrate(
            common: common, target: "/nucleic-tests-6i4/p", source: "/nucleic-tests-6i4/p/.nucleic/worktrees/chat",
            branch: branch, strategy: strategy, phase: .integrating)
    }

    /// T6h-12. The row of an End Rebase item is short and says what End Rebase does: M79 (through the scanner), not the
    /// old wrapper ("Recovering the interrupted merge … retried on the next ship", about 680 characters, contradictory).
    /// With 40-character names the text is under 300 characters; with 120-character names (the bound `GitRecoveryText.name`
    /// puts on a name) "End Rebase" still comes within the first 200 characters, so the row's eight-line limit never cuts
    /// it. The text is the corpus's, byte for byte; the title of the item's action is in it.
    /// FAILS with the old wrapper for `endsRebase` items: the summary is the wrapper, 300+ characters, "retried on the next
    /// ship".
    /// Revert (row i-row): AppStore+GitRecovery.swift, the scanner's `.deferred` arm: delete the line `item.summary =
    /// HostGitRecoveryTexts.endRebaseSummary(source: record.source.branch)`.
    @Test func theEndRebaseRowIsShortAndSaysWhatItDoes() throws {
        let reason = HostGitAutostashKept(verb: "rebase").recoveryReason
        for length in [40, 120] {
            let name = String(repeating: "b", count: length)
            let item = try #require(GitRecoveryScanner.item(
                for: .deferred(record(branch: name, strategy: "rebase"), reason), repository: common))
            #expect(item.endsRebase)
            #expect(item.summary == HostGitRecoveryTexts.endRebaseSummary(source: name), "\(length)")
            // Round 6j (value changed by a planned decision: M79', owner default W-5): the branch is shown at most 60 code
            // points, then "…"; a 40-character name is shown whole.
            if length <= 60 {
                #expect(item.summary.contains(name), "\(length)")
            } else {
                #expect(item.summary.contains(String(name.prefix(60)) + "\u{2026}"), "\(length)")
                #expect(!item.summary.contains(String(repeating: "b", count: 61)), "\(length)")
            }
            let cut = try #require(item.summary.range(of: HostGitRecoveryTexts.endRebaseAction), "\(length)")
            #expect(item.summary.distance(from: item.summary.startIndex, to: cut.lowerBound) < 200, "\(length)")
            #expect(!item.summary.contains("next ship") && !item.summary.contains("Recovering"), "\(length)")
            if length == 40 { #expect(item.summary.count < 300, "\(item.summary.count)") }
        }
    }

    /// T6h-25. The other deferred records keep the wrapper but name their own operation: a rebase record says "rebase" (the
    /// record's strategy, compared by bytes), a merge or squash record says "merge" as before. No End Rebase item is made
    /// of them (not the app's autostash reason), and they are marked deferred (what keeps the refresh from removing them).
    /// FAILS with "merge" for everything: the rebase record says "interrupted merge".
    /// Revert: AppStore+GitRecovery.swift, the scanner's `.deferred` arm: `let verb = …` replaced by `let verb = "merge"`.
    @Test func aDeferredRebaseRecordSaysRebase() throws {
        for strategy in ["rebase", "merge", "squash"] {
            let item = try #require(GitRecoveryScanner.item(
                for: .deferred(record(branch: "chat", strategy: strategy), "x"), repository: common))
            let verb = strategy == "rebase" ? "rebase" : "merge"
            #expect(item.summary.hasPrefix("Recovering the interrupted \(verb) of chat into main failed"), "\(item.summary)")
            #expect(item.summary.hasSuffix("it is retried on the next ship."), "\(item.summary)")
            #expect(!item.endsRebase && item.isDeferred, "\(strategy)")
        }
    }
}

// MARK: - The list after a ship (T6h-15, H3-D186)

@MainActor
@Suite("round 6i (W4): settled items leave the list", .serialized, .isolatedContainerSettings)
struct GitRecoverySettledRoundSixITests {
    /// T6h-15. A kept stash and an attention record are listed by the refresh; once their records are settled (a later ship
    /// restored the stash, the record is completed; the other was acknowledged), the next refresh drops exactly those two
    /// items. Every other item stays: an End Rebase item, a deferred item, an unreadable entry, a reclaimed branch's item,
    /// all of THIS repository, and a needs-decision item of ANOTHER repository (absent from this listing without being
    /// settled).
    /// FAILS without the removal: the two settled items stay listed (the list never shrank).
    /// Revert (row i-settled): AppStore+GitRecovery.swift, `refreshGitRecoveryItems`: delete the `gitRecovery.items
    /// .removeAll { … isSettledAway … }` call.
    @Test(.hostGitTestTrust) func aSettledItemLeavesTheList() async throws {
        let f = try W6IFixture()
        defer { f.remove() }
        let retained = W6IRecords.integrate(
            common: f.common, target: f.work, source: f.work, branch: "chat", strategy: "merge", phase: .retained,
            retainedReason: "it could not be restored automatically")
        let attention = W6IRecords.integrate(
            common: f.common, target: f.work, source: f.work, branch: "chat", strategy: "merge", phase: .needsAttention,
            attention: "x")
        try f.plant(retained)
        try f.plant(attention)
        let store = try f.makeStore()

        func protected(_ id: String, _ kind: GitRecoveryItem.Kind, repository: String? = nil) -> GitRecoveryItem {
            GitRecoveryItem(
                id: id, kind: kind, repository: repository ?? f.journal.commonDir, checkoutPath: nil, targetRef: nil,
                sourceBranch: nil, summary: id, stashOID: nil, recoveryRef: nil)
        }
        let endRebase = try #require(GitRecoveryScanner.item(
            for: .deferred(W6IRecords.integrate(
                common: f.common, target: f.work, source: f.work + "/.nucleic/worktrees/chat", branch: "chat",
                phase: .integrating), f.rebaseReason),
            repository: f.journal.commonDir))
        let deferred = try #require(GitRecoveryScanner.item(
            for: .deferred(W6IRecords.integrate(
                common: f.common, target: f.work, source: f.work, branch: "chat", strategy: "merge", phase: .integrating),
                "x"),
            repository: f.journal.commonDir))
        #expect(endRebase.endsRebase && endRebase.isDeferred && deferred.isDeferred)
        let unreadable = protected(f.journal.directory + "/junk.json", .journalUnreadable)
        let branch = protected("gop-6i4-branch", .branchRetained)
        let elsewhere = protected("gop-6i4-elsewhere", .needsDecision, repository: "/nucleic-tests-6i4/other/.git")
        let stays = [endRebase, deferred, unreadable, branch, elsewhere]
        store.gitRecovery.items = stays

        try await f.trusted { await store.refreshGitRecoveryItems(repositoryRoot: f.work) }
        let listedIDs = Set(store.gitRecovery.items.map(\.id))
        #expect(listedIDs.contains(retained.operationID) && listedIDs.contains(attention.operationID),
                "the unfinished records were not listed: \(listedIDs)")

        // A later ship settles the first (its stash restored: completed) and the user acknowledged the second.
        try f.plant(W6IRecords.integrate(
            common: f.common, target: f.work, source: f.work, branch: "chat", strategy: "merge", phase: .completed,
            operationID: retained.operationID))
        try f.plant(W6IRecords.integrate(
            common: f.common, target: f.work, source: f.work, branch: "chat", strategy: "merge", phase: .needsAttention,
            attention: "x", acknowledged: true, operationID: attention.operationID))

        try await f.trusted { await store.refreshGitRecoveryItems(repositoryRoot: f.work) }

        #expect(store.gitRecovery.items.map(\.id).sorted() == stays.map(\.id).sorted(),
                "\(store.gitRecovery.items.map(\.id))")
        for item in stays { #expect(store.gitRecovery.items.contains(item), "\(item.id) was changed") }
    }
}
#endif
