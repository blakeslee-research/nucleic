// H3, the launch-alert round (owner report of 2026-12-04, release 1047): who is told about a git refusal, when, and where
// it can be read afterwards.
//
// - A call of the app's hardened git has an ORIGIN (`HostGitCallOrigin`): `user` (default) or `background` (a timer, a
//   launch-time pass). A refusal is the same either way; a notice of a BACKGROUND call is logged and listed, and shows no
//   red bubble (`presentHostGitNotice`). The ten-minute de-duplication is kept apart per origin, so a background refusal
//   at launch can never swallow the bubble of the same refusal when the user then acts.
// - The last 20 notices are kept (`HostGitNoticeHistory`), with the repeat count of a key, a count of the ones not looked
//   at yet, "Done" and "Clear".
// - `reconstructLocks` runs no git for a chat whose folder is gone or whose `.git` pointer names a missing admin folder.
// - The hooks notice (M18) is told once per repository AND hooks setting, remembered across launches in the defaults.
//
// Real git in throwaway folders (`nucleic-tests-…`); the defaults are an in-memory `UserDefaults` (never the real suite);
// no real home, data root or control base. POSIX and DEBUG only (task-local seams).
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

private func canonicalNoticePath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func pollNotices(timeoutMs: Int = 8000, _ condition: @MainActor () -> Bool) async -> Bool {
    var waited = 0
    while waited < timeoutMs {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
        waited += 25
    }
    return await condition()
}

/// A repository with a chat folder whose `.git` pointer can be made to name a folder that is not the chat's own admin
/// folder: the refusal the owner's launch showed (`pointer-mismatch`), by the sweeper's own recipe.
private struct RefusalLab {
    let repo: GitTestRepo
    let database: GRDBMetadataStore
    let manager: GitWorktreeManager
    let project: Project
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func make() async throws -> RefusalLab {
        let repo = try await GitTestRepo()
        do {
            try repo.write(".gitignore", ".build/\n")
            try await repo.run(["add", ".gitignore"])
            try await repo.run(["commit", "-m", "ignore build output"])
            let database = try GRDBMetadataStore(path: nil)
            let project = repo.project()
            try await database.saveProject(project)
            return RefusalLab(repo: repo, database: database, manager: GitWorktreeManager(), project: project)
        } catch {
            repo.cleanup()
            throw error
        }
    }

    func chat(_ slug: String, save: Bool = true) async throws -> Worktree {
        let id = SessionID.generate()
        let worktree = try await manager.create(for: id, in: project, base: "main", slug: slug)
        let session = Session(
            id: id, projectID: project.id, backend: .codex, title: slug,
            status: .awaitingInput, worktreePath: worktree.path, branch: worktree.branch,
            baseSHA: worktree.baseSHA, transcriptPath: "/tmp/\(slug).jsonl",
            createdAt: t0, updatedAt: t0)
        if save { try await database.saveSession(session) }
        try repo.write(".build/debug/large.o", "large", in: worktree.path)
        return worktree
    }

    func sweeper() -> InactiveWorktreeArtifactSweeper {
        InactiveWorktreeArtifactSweeper(database: database, worktrees: manager, interval: .seconds(60))
    }

    func adminFolder(of worktree: Worktree) throws -> String {
        let text = try String(
            contentsOfFile: (worktree.path as NSString).appendingPathComponent(".git"), encoding: .utf8)
        return String(text.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func point(_ worktree: Worktree, at admin: String) throws {
        try "gitdir: \(admin)\n".write(
            toFile: (worktree.path as NSString).appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    }

}

private func refusalLines(_ capture: HostGitLogCapture) -> [String] {
    capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.location.refused") }
}

// MARK: - 1 and 2: the origin, and what a refusal does

/// Throwaway repositories for the profile builder: plain git with a developer-free environment, a home and a global
/// config of their own, and a fresh data root per "process lifetime" (a new profile folder, so the build runs again).
private final class HooksRig: @unchecked Sendable {
    let root: String
    let agent: String
    let home: String
    let globalConfig: String
    private let lock = NSLock()
    private var lifetimes = 0

    init() throws {
        TestProcessGuards.install()
        let base = NSTemporaryDirectory() + "/nucleic-tests-hooks-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        root = canonicalNoticePath(base)
        agent = root + "/agent"
        home = root + "/home"
        globalConfig = home + "/gitconfig"
        for folder in [agent, home] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        try Data().write(to: URL(fileURLWithPath: globalConfig))
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    private var environment: [String: String] {
        var environment: [String: String] = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": globalConfig,
            "GIT_TERMINAL_PROMPT": "0", "LANG": "C",
        ]
        if let temporary = ProcessInfo.processInfo.environment["TMPDIR"] { environment["TMPDIR"] = temporary }
        return environment
    }

    private func run(_ arguments: [String], cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "HooksRig", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")) failed",
            ])
        }
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult
    func git(_ arguments: [String], in cwd: String) throws -> String { try run(arguments, cwd: cwd) }

    func repository(_ name: String, hooksPath: String?) throws -> HostGitLocation {
        let workTree = agent + "/" + name
        try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: workTree)
        try Data("a\n".utf8).write(to: URL(fileURLWithPath: workTree + "/a.txt"))
        try git(["add", "a.txt"], in: workTree)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init"], in: workTree)
        if let hooksPath { try git(["config", "core.hooksPath", hooksPath], in: workTree) }
        let canonical = canonicalNoticePath(workTree)
        return HostGitLocation(
            workTree: canonical, gitDirectory: canonical + "/.git", commonDirectory: canonical + "/.git",
            isLinkedWorktree: false)
    }

    struct Seen {
        let notices: [HostGitNotice]
        let origins: [HostGitCallOrigin]
    }

    /// One "process lifetime": a fresh capture (the once-only table of the process), a fresh profile folder, the given
    /// defaults, the profile of each repository built.
    func build(
        _ locations: [HostGitLocation], defaults: UserDefaults, origin: HostGitCallOrigin = .user
    ) async -> Seen {
        let data: String = lock.withLock {
            lifetimes += 1
            return root + "/data-\(lifetimes)"
        }
        try? FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: Set(locations.map(\.commonDirectory)), agentWritableRoots: [agent],
            exemptCommonDirectories: [])
        let capture = HostGitLogCapture()
        let environment = self.environment
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git"] + arguments
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "HooksRig", code: Int(process.terminationStatus))
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        let home = self.home
        await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitHooksNoticeMemory.$testDefaults.withValue(HostGitHooksNoticeMemory.Injected(defaults)) {
                await HostGitCallOrigin.carrying(origin) {
                    await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home]) {
                        for location in locations {
                            _ = await HostGitReadRepository.readLocation(
                                for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: false,
                                dataRoot: URL(fileURLWithPath: data), probe: probe)
                        }
                    }
                }
            }
        }
        return Seen(notices: capture.notices, origins: capture.noticeOrigins)
    }
}

// MARK: - 3: the lock rebuild at launch, and the launch passes

@MainActor
@Suite(
    "host-git notice origin: lock rebuild and launch passes", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct HostGitLockRebuildOriginTests {
    private func makeStore(repo: GitTestRepo) throws -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        return AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container + "/transcripts"), now: now
        ) { session in
            // A scripted agent that writes a file into its worktree, then finishes.
            let path = session.worktreePath ?? ""
            return ScriptedBackend { events, _ in
                events.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-notice", model: "m", cwd: path, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (path as NSString).appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
                events.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                events.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private struct Chats {
        let store: AppStore
        let project: Project
        let ids: [SessionID]
        let paths: [String]
    }

    private func chats(_ titles: [String], repo: GitTestRepo) async throws -> Chats {
        let store = try makeStore(repo: repo)
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        var ids: [SessionID] = []
        for title in titles {
            let id = try await store.createSession(in: project, title: title, prompt: "go")
            ids.append(id)
            #expect(await pollNotices { store.summaries.first { $0.id == id }?.status == .awaitingInput })
        }
        let sessions = await store.sessions(for: project.id)
        let paths = try ids.map { id in try #require(sessions.first { $0.id == id }?.worktreePath) }
        return Chats(store: store, project: project, ids: ids, paths: paths)
    }

    private func holders(_ store: AppStore) async -> Set<SessionID> {
        let files = await store.lockQueueSnapshot().files.filter { $0.path == "made.txt" }
        return Set(files.flatMap(\.holders).map(\.sessionID))
    }

    /// Change 3 (`AppStore.reconstructLocks`, the dead-folder skip): one healthy chat, one whose folder is gone, one
    /// whose `.git` pointer names an admin folder that does not exist. Git runs only for the healthy one: no refusal is
    /// logged, no notice is raised, and the healthy chat's locks are rebuilt as before. Before the skip the other two
    /// ran `git diff` and were refused as `pointer-mismatch` (the launch banner of release 1047).
    /// Revert (3): the `if let path = session.worktreePath, … { …; continue }` block of `reconstructLocksPass` removed:
    /// two refusal lines and two notices.
    @Test func reconstructLocksRunsNoGitForADeadFolderAndStillSeedsTheHealthyChat() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let setup = try await chats(["healthy", "gone", "orphan"], repo: repo)
        try FileManager.default.removeItem(atPath: setup.paths[1])
        try "gitdir: \(repo.container)/no-such-admin-folder\n".write(
            toFile: setup.paths[2] + "/.git", atomically: true, encoding: .utf8)
        #expect(InactiveWorktreeArtifactSweeper.missingAdminFolder(ofWorktreeAt: setup.paths[2]) != nil)
        let capture = HostGitLogCapture()

        await HostGitNotices.$testCapture.withValue(capture) { await setup.store.reconstructLocks() }

        #expect(refusalLines(capture).isEmpty, "git ran in a dead folder: \(refusalLines(capture))")
        #expect(capture.notices.isEmpty, "a notice was raised for a dead folder: \(capture.notices)")
        #expect(await holders(setup.store) == [setup.ids[0]])
    }

}
#endif
