// H3 landing 1, round 6j (writer 6j-W4, `.orchestra-notes/h3-6j-plan.md` section 4, 6j-W4; reviews Z6i-1, T6i-7): End
// Rebase runs in, and is checked against, the SESSION's recorded worktree path; the joined outcome message; the failure
// text keeps a command and its reason whole.
//
// - H3-D195 (Z6i-1): a chat that replaced its own worktree folder by a link to another linked worktree of the same
//   repository (outside the project, with a planted `rebase-merge` and a forged record) gets no `rebase --quit` and no
//   `symbolic-ref` in that other folder: git is asked in the session's path, where the runner's link-free walk refuses it.
// - H3-D212 (W-2): M75' and M76b are ONE message when both apply.
// - T6i-7: the End Rebase failure text is bounded at 2000, so no refusal text the product makes is cut between a command
//   it names for the agent and the reason that follows.
//
// Real git in throwaway repositories (plain git for the set-up, bounded: 30 s, then killed). Every store test carries
// `.hostGitTestTrust` (an isolated data root, a home that is not the developer's) and injects its trust snapshot with
// `HostGitTrust.$override`. Temporary folders: `nucleic-tests-6j4-…` only, removed in `defer`. POSIX and DEBUG only
// (task-local seams). Each test's comment names the one-edit revert that makes it fail (plan row j-er-sessionpath and the
// T6i-7 rows).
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

private struct W6J4Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Lines a `@Sendable` seam records and the test reads (the seam must have been reached, or a pass proves nothing).
private final class W6J4Box: @unchecked Sendable {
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

private enum W6J4Git {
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
            .appendingPathComponent("nucleic-tests-6j4-out-\(UUID().uuidString)")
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
            throw W6J4Failure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw W6J4Failure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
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
private enum W6J4Records {
    static let object = String(repeating: "a", count: 40)

    static func integrate(
        common: String, target: String, source: String, sourceGitDir: String, branch: String
    ) -> GitOperationRecord {
        let op = GitOperationJournal.newOperationID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let targetPlace = GitOperationSafety.CheckoutIdentity(worktreePath: target, gitDir: "", commonDir: common)
        let sourcePlace = GitOperationSafety.CheckoutIdentity(
            worktreePath: source, gitDir: sourceGitDir, commonDir: common)
        return GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: op,
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now, owner: .current, commonDir: common,
            target: .init(checkout: targetPlace, ref: "main", oidBefore: object, originalBranch: nil, originalHeadOID: nil),
            source: .init(checkout: sourcePlace, branch: branch, oid: object),
            strategy: "rebase", commitMessage: "", stash: nil,
            resultOID: nil, resync: nil, phase: .integrating, outcome: nil, attention: nil,
            acknowledgedAt: nil, history: [])
    }
}

/// A repository `q/r` (on `main`: `a.txt` "base", `b.txt` "b") inside the agent-writable root `q` of a scratch folder named
/// `nucleic-tests-6j4-…`. Every path is canonical. A second folder `outside` of the scratch folder lies outside every root.
@MainActor
private struct W6J4Fixture {
    let scratch: String
    let root: String
    let work: String
    var outside: String { scratch + "/outside" }

    var common: String { work + "/.git" }
    var journal: GitOperationJournal { GitOperationJournal(commonDir: common) }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var rebaseReason: String { HostGitAutostashKept(verb: "rebase").recoveryReason }

    init() throws {
        let tag = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-6j4-\(tag)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = W6J4Git.canonical(raw)
        root = scratch + "/q"
        work = root + "/r"
        do {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try W6J4Git.run(["init", "-q", "-b", "main", work], in: work)
            try W6J4Git.run(["config", "user.name", "Nucleic Test"], in: work)
            try W6J4Git.run(["config", "user.email", "test@nucleic.invalid"], in: work)
            try W6J4Git.run(["config", "commit.gpgsign", "false"], in: work)
            try Data("base\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data("b\n".utf8).write(to: URL(fileURLWithPath: work + "/b.txt"))
            try W6J4Git.run(["add", "a.txt", "b.txt"], in: work)
            try W6J4Git.run(["commit", "-q", "-m", "initial"], in: work)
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

    /// Records, in the store's database, the project whose root is this fixture's main checkout and a chat of it working
    /// in `worktree` on `branch`.
    func record(in store: AppStore, chatWorktree worktree: String, branch: String) async throws {
        let moment = Date(timeIntervalSince1970: 1_700_000_000)
        let project = Project(name: "6j4 project", rootPath: work, defaultBranch: "main", createdAt: moment)
        try await store.database.saveProject(project)
        try await store.database.saveSession(Session(
            id: SessionID(rawValue: "6j4-chat-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project.id,
            backend: .claudeCode, title: "6j4 chat", worktreePath: worktree, branch: branch,
            transcriptPath: scratch + "/6j4-chat.jsonl", createdAt: moment, updatedAt: moment))
    }

    func plant(_ record: GitOperationRecord) throws {
        try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        try GitOperationJournal.encode(record).write(
            to: URL(fileURLWithPath: journal.directory + "/\(record.operationID).json"))
    }

    /// A linked worktree at `folder` on a new branch `branch` whose `rebase --autostash main` stopped on a conflict in
    /// `a.txt`, with the change to `b.txt` held as the rebase's autostash; returns its admin directory.
    func stoppedRebase(at folder: String, branch: String) throws -> String {
        try W6J4Git.run(["worktree", "add", "-q", "-b", branch, folder], in: work)
        try Data("chat\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        try W6J4Git.run(["commit", "-q", "-am", "chat edit"], in: folder)
        try Data("main\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
        try W6J4Git.run(["commit", "-q", "-am", "main edit"], in: work)
        try Data("dirty\n".utf8).write(to: URL(fileURLWithPath: folder + "/b.txt"))
        let stopped = try W6J4Git.run(["rebase", "--autostash", "main"], in: folder, allowFailure: true)
        guard stopped.status != 0 else { throw W6J4Failure("the rebase did not stop") }
        let name = folder.split(separator: "/").last.map(String.init) ?? ""
        let admin = common + "/worktrees/" + name
        guard W6J4Git.exists(admin + "/rebase-merge/autostash") else { throw W6J4Failure("the rebase holds no autostash") }
        return admin
    }

    /// The End Rebase item launch recovery lists for a stopped rebase of `branch` in `source` (the app's own reason), and
    /// its record. The repository is named in `canonicalPath` spelling, which End Rebase's identity check compares it with.
    func rebaseItem(
        source: String, sourceGitDir: String, branch: String
    ) throws -> (item: GitRecoveryItem, record: GitOperationRecord) {
        let record = W6J4Records.integrate(
            common: common, target: work, source: source, sourceGitDir: sourceGitDir, branch: branch)
        let item = try #require(GitRecoveryScanner.item(
            for: .deferred(record, rebaseReason), repository: GitOperationSafety.canonicalPath(common)))
        #expect(item.endsRebase)
        return (item, record)
    }
}

// MARK: - H3-D195: End Rebase never follows a linked chat worktree

@MainActor
@Suite("round 6j (W4): End Rebase in the session's own folder", .serialized, .isolatedContainerSettings)
struct GitRecoveryEndRebaseSessionPathRoundSixJTests {
    /// Z6i-1 (reopens T6h-4). An agent replaced its chat's worktree folder by a LINK to another linked worktree of the same
    /// repository that lies outside the project (here `scratch/outside`, outside the agent-writable root), planted a
    /// stopped rebase there (`head-name` = the chat's branch) and forged a record whose source checkout is that outside
    /// folder. The chat's session records the LINK as its worktree path. End Rebase must act in the session's recorded path
    /// (where the runner's link-free walk refuses the link), never in the record's folder: it answers false, no `rebase`
    /// and no `symbolic-ref` is spawned, the outside checkout's rebase is still in progress and its HEAD is still detached,
    /// the item stays. The target it names (the dialog's folder) is the session's own path, the link.
    /// FAILS with 6i's D3: `endRebaseTarget` answers the record's folder, `rebase --quit` and `symbolic-ref` run in the
    /// outside checkout and point it at the chat's branch.
    /// Revert (row j-er-sessionpath): AppStore+GitRecovery.swift, `endRebaseTarget(of:sessions:projects:)`: `return
    /// (session.title, path)` → `return (session.title, folder)`.
    @Test(.hostGitTestTrust) func endRebaseNeverFollowsALinkedChatWorktree() async throws {
        let f = try W6J4Fixture()
        defer { f.remove() }
        let admin = try f.stoppedRebase(at: f.outside, branch: "chat")
        let worktreeBase = f.work + "/.nucleic/worktrees"
        try FileManager.default.createDirectory(atPath: worktreeBase, withIntermediateDirectories: true)
        let link = worktreeBase + "/chat"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: f.outside)
        let (item, record) = try f.rebaseItem(source: f.outside, sourceGitDir: admin, branch: "chat")
        try f.plant(record)
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: link, branch: "chat")
        store.gitRecovery.items = [item]
        store.lastError = nil
        let outsideHead = try W6J4Git.run(["rev-parse", "HEAD"], in: f.outside).out

        // The session is found (the canonical compare), and its recorded path, not the record's folder, is the target.
        let target = await store.endRebaseTarget(for: item)
        #expect(target?.folder == link, "the target folder is \(target?.folder ?? "nil")")
        #expect(target?.folder != item.checkoutPath)

        let box = W6J4Box()
        let watch: @Sendable (String) -> Void = { box.add($0) }
        let ended = try await f.trusted {
            await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(watch) {
                await store.endGitRecoveryRebase(item.id)
            }
        }

        #expect(!ended)
        #expect(!box.lines.contains("rebase") && !box.lines.contains("symbolic-ref"), "spawned \(box.lines)")
        #expect(W6J4Git.exists(admin + "/rebase-merge"), "the outside checkout's rebase was ended")
        #expect(try W6J4Git.run(["symbolic-ref", "-q", "HEAD"], in: f.outside, allowFailure: true).status != 0,
                "the outside checkout was pointed at a branch")
        #expect(try W6J4Git.run(["rev-parse", "HEAD"], in: f.outside).out == outsideHead)
        let said = try #require(store.lastError)
        #expect(said == HostGitRecoveryTexts.endRebaseRefusedText || said == GitRecoveryPresentation.actionFailedText,
                "\(said)")
        #expect(store.gitRecovery.items.map(\.id) == [item.id])
    }

    /// H3-D212 (W-2). The rebase ended, HEAD was not put back (the seam: a `HEAD.lock` appears right before
    /// `symbolic-ref`), and the record could not be acknowledged (a live lease this test holds): ONE message, M75' and then
    /// M76b, with no second "Nucleic ended the rebase" and not the stand-alone M76. The action answers true; the item stays
    /// without End Rebase.
    /// FAILS with the old join (a space and M76 after M75): the message does not end with M76b and holds M76.
    /// Revert (row j-joined): AppStore+GitRecovery.swift, `endGitRecoveryRebase`: `HostGitRecoveryTexts
    /// .endRebaseAlsoNotAcknowledgedText` → `" " + HostGitRecoveryTexts.endRebaseNotAcknowledgedText`.
    @Test(.hostGitTestTrust) func theJoinedOutcomeTextIsShort() async throws {
        let f = try W6J4Fixture()
        defer { f.remove() }
        let chat = f.work + "/.nucleic/worktrees/chat"
        let admin = try f.stoppedRebase(at: chat, branch: "chat")
        let (item, record) = try f.rebaseItem(source: chat, sourceGitDir: admin, branch: "chat")
        try f.plant(record)
        let store = try f.makeStore()
        try await f.record(in: store, chatWorktree: chat, branch: "chat")
        store.gitRecovery.items = [item]
        store.lastError = nil
        let box = W6J4Box()
        let lockHead: @Sendable (String) -> Void = { verb in
            box.add(verb)
            if verb == "symbolic-ref" { FileManager.default.createFile(atPath: admin + "/HEAD.lock", contents: Data()) }
        }

        let ended = try await f.trusted { () async throws -> Bool in
            let held = try #require(try f.journal.claim(record.operationID), "the test could not hold the lease")
            defer { held.finish() }
            return await NucleicCore.GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(lockHead) {
                await store.endGitRecoveryRebase(item.id)
            }
        }

        #expect(box.lines.contains("symbolic-ref"), "the seam was not reached: \(box.lines)")
        #expect(ended)
        let message = try #require(store.lastError)
        let lead = HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "REASON-6J4").components(separatedBy: "REASON-6J4")[0]
        #expect(message.hasPrefix(lead), "\(message)")
        #expect(message.hasSuffix(HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText), "\(message)")
        #expect(!message.contains(HostGitRecoveryTexts.endRebaseNotAcknowledgedText), "\(message)")
        #expect(message.components(separatedBy: "Nucleic ended the rebase").count == 2, "\(message)")
        #expect(store.gitRecovery.items.map(\.id) == [item.id])
        #expect(store.gitRecovery.items.first?.endsRebase == false)
    }
}

// MARK: - T6i-7: the failure text keeps a command and its reason whole

@Suite("round 6j (W4): End Rebase failure texts", .isolatedContainerSettings)
struct GitRecoveryEndRebaseFailureTextRoundSixJTests {
    /// Every refusal of the hardened runner the product can raise, built through the product's own constructors (every
    /// case, every value of every enum a case takes), with an agent route (no hash).
    private static func refusals() -> [(label: String, refusal: HostGitRefusal)] {
        var made: [(String, HostGitRefusal)] = []
        func add(_ label: String, _ refusal: HostGitRefusal) { made.append((label, refusal)) }
        let hash = "0badc0de"
        for refusal in HostGitLocationRefusal.allCases { add("location \(refusal.detailCode)", .location(refusal, repositoryHash: nil)) }
        add("gitLFSMissing", .gitLFSMissing)
        add("quarantined", .quarantined(repositoryHash: hash))
        for failure in HostGitProfileFailure.allCases { add("profile \(failure.rawValue)", .profileUnavailable(failure, repositoryHash: hash)) }
        add("shallowWriteInProfile", .shallowWriteInProfile(flag: "--update-shallow"))
        add("verbRefusedInProfile", .verbRefusedInProfile(argument: "worktree prune"))
        add("partialCloneWrite", .partialCloneWrite(repositoryHash: hash))
        add("stashWithGitlink", .stashWithGitlink(repositoryHash: hash))
        add("mergeWithGitlink", .mergeWithGitlink(repositoryHash: hash))
        for verb in ["merge", "pull", "commit", "rebase", "status"] {
            add("autostash \(verb)", .autostashPresent(verb: verb, repositoryHash: hash, folder: String(repeating: "w", count: 300)))
            add("autostash \(verb) no folder", .autostashPresent(verb: verb, repositoryHash: hash))
        }
        for operation in HostGitPendingOperation.allCases {
            for occasion in HostGitCommitOccasion.allCases {
                add("operation \(operation) \(occasion)", .operationInProgress(operation, occasion: occasion, repositoryHash: hash))
            }
        }
        add("unknownExtension", .unknownExtension(name: "worktreeconfig", repositoryHash: hash))
        add("gitProtocolRemote", .gitProtocolRemote(remoteName: "origin"))
        for step in HostGitLinkedFolderStep.allCases { add("linkedFolder \(step)", .linkedFolder(step)) }
        for verb in HostGitSetupVerb.allCases {
            for before in [false, true] {
                add("setup \(verb) \(before)", .setupDestinationReplaced(verb, repositoryHash: nil, beforeSpawn: before))
            }
        }
        add("cloneAcrossVolumes", .cloneAcrossVolumes)
        add("settingsChangeNotSaved", .settingsChangeNotSaved(repositoryHash: hash))
        add("outputTooLarge", .outputTooLarge)
        return made.map { (label: $0.0, refusal: $0.1) }
    }

    /// T6i-7. At the old bound of 200 code points the End Rebase failure text of `.tooManyPacks` was cut at 179-195, which
    /// kept a command for the agent and dropped the reason after it. With the bound at 2000, the failure text of EVERY
    /// refusal the product can raise holds the refusal's whole text (escaped, never cut), so a text that names a command
    /// for the agent holds the reason sentence after its last command, in full; the same holds for M75' (the head-not-
    /// restored text) built from the same refusal. The test is not vacuous: some refusal's reason ends beyond the 200th
    /// code point, and the longest refusal text stays under the bound (if a refusal text ever outgrows 2000 this says so).
    /// FAILS with the bound back at 200: the failure text of a long refusal ends in "…" and lacks its reason.
    /// Revert (row j-m75-route): AppStore+GitRecovery.swift, `GitRecoveryText.endRebaseFailureText`: `limit: 2000` →
    /// `limit: 200`.
    @Test(.hostGitTestTrust) func noRefusalTextIsCutBetweenAnAgentCommandAndItsReason() {
        let reason = GitRecoveryText.escaped(HostGitRefusal.agentSandboxReason, limit: 100_000)
        var withCommand = 0
        var reasonBeyond200 = 0
        var longest = 0
        for (label, refusal) in Self.refusals() {
            let described = refusal.description
            let whole = GitRecoveryText.escaped(described, limit: 100_000)
            longest = max(longest, whole.unicodeScalars.count)
            let failure = GitRecoveryText.endRebaseFailureText(refusal)
            #expect(failure == "Nucleic couldn't end the rebase: " + whole, "\(label): cut")
            let notRestored = HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: described)
            #expect(notRestored.contains(whole), "\(label): M75' cut")
            guard described.contains(HostGitRefusal.agentCommandLead) else { continue }
            withCommand += 1
            let lead = GitRecoveryText.escaped(HostGitRefusal.agentCommandLead, limit: 100_000)
            for text in [failure, notRestored] {
                guard let lastCommand = text.range(of: lead, options: .backwards),
                      let said = text.range(of: reason, options: .backwards)
                else {
                    Issue.record("\(label): the reason after the agent's command is missing")
                    continue
                }
                #expect(lastCommand.upperBound <= said.lowerBound, "\(label)")
            }
            if let said = whole.range(of: reason, options: .backwards),
               whole.unicodeScalars.distance(from: whole.unicodeScalars.startIndex, to: said.upperBound) > 200 {
                reasonBeyond200 += 1
            }
        }
        #expect(withCommand > 5, "only \(withCommand) refusals name a command")
        #expect(reasonBeyond200 > 0, "no refusal text has its reason beyond the old bound: the test proves nothing")
        #expect(longest <= 2000, "the longest refusal text is \(longest) code points: past the bound")
    }
}
#endif
