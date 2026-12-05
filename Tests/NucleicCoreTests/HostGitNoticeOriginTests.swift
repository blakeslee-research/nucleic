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

/// An in-memory `UserDefaults` (a real suite reaches cfprefsd and leaves a plist in the developer's home). Only the
/// accessors `HostGitHooksNoticeMemory` uses are overridden.
private final class NoticeMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    init() { super.init(suiteName: "nucleic-notice-test-\(UUID().uuidString)")! }

    override func object(forKey key: String) -> Any? { lock.withLock { storage[key] } }
    override func stringArray(forKey key: String) -> [String]? { lock.withLock { storage[key] as? [String] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { storage[key] = value } }
    override func removeObject(forKey key: String) { lock.withLock { storage[key] = nil } }
}

private func canonicalNoticePath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

@MainActor
private func makeNoticeStore(transcripts: String) throws -> AppStore {
    AppStore(
        database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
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

    /// A chat whose pointer names ANOTHER chat's existing admin folder: a real `pointer-mismatch` for any hardened call.
    func mismatchedChat() async throws -> Worktree {
        let victim = try await chat("victim")
        let other = try await chat("other", save: false)
        try point(victim, at: try adminFolder(of: other))
        return victim
    }
}

private func refusalLines(_ capture: HostGitLogCapture) -> [String] {
    capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.location.refused") }
}

// MARK: - 1 and 2: the origin, and what a refusal does

@MainActor
@Suite("host-git notice origin: background refusals are listed, not shown", .serialized, .isolatedContainerSettings)
struct HostGitNoticeOriginTests {
    /// Change 1 and 2 (`InactiveWorktreeArtifactSweeper.sweep`, `HostGitNotices.post`, `presentHostGitNotice`): the
    /// artifact sweep is a background caller. Its refusal (the hardened `clean` of a chat whose pointer names another
    /// chat's folder) is logged as before, arrives at the sink with origin `background`, and `presentHostGitNotice` lists
    /// it (origin background) and logs one line with no path, but sets no `lastError`: no red bubble.
    /// Revert (1+2): the `await HostGitCallOrigin.background { await sweepPass() }` wrapper of `sweep()` replaced by
    /// `await sweepPass()`: the origin is `user`, and the history row is a user's.
    @Test func aBackgroundRefusalIsLoggedAndListedButShowsNoBubble() async throws {
        let lab = try await RefusalLab.make()
        defer { lab.repo.cleanup() }
        _ = try await lab.mismatchedChat()
        let store = try makeNoticeStore(transcripts: lab.repo.container + "/transcripts")
        let capture = HostGitLogCapture()

        await HostGitNotices.$testCapture.withValue(capture) { await lab.sweeper().sweep() }

        #expect(capture.notices.count == 1)
        #expect(capture.notices.first?.kind == .locationRefused)
        #expect(capture.notices.first?.detail == "pointer-mismatch")
        #expect(capture.noticeOrigins == [.background])
        #expect(refusalLines(capture) == ["hostgit.location.refused repo=- verb=clean reason=pointer-mismatch"])

        let notice = try #require(capture.notices.first)
        HostGitNotices.$testCapture.withValue(capture) {
            store.presentHostGitNotice(notice, origin: capture.noticeOrigins[0])
        }
        #expect(store.lastError == nil, "a background notice showed the red bubble")
        let rows = store.hostGitNoticeHistory.entries
        #expect(rows.count == 1)
        #expect(rows.first?.isBackground == true)
        #expect(rows.first?.count == 1)
        #expect(rows.first?.text.hasPrefix("Nucleic stopped running git") == true)
        #expect(store.hostGitNoticeHistory.unseenCount == 1)
        #expect(capture.lines.map(\.line).contains(
            "hostgit.notice.background kind=locationRefused verb=clean reason=pointer-mismatch"))
        // One line, constant words and the codes; no path.
        let written = capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.notice.background") }
        #expect(written.count == 1)
        #expect(written.allSatisfy { !$0.contains("/") })
    }

    /// The same refusal made by a call the user started (the origin is the default, `user`): `lastError` is set as it
    /// always was, and the list holds a row of origin user.
    @Test func theSameRefusalAsAUserCallShowsTheBubbleAndIsListedToo() async throws {
        let lab = try await RefusalLab.make()
        defer { lab.repo.cleanup() }
        let victim = try await lab.mismatchedChat()
        let store = try makeNoticeStore(transcripts: lab.repo.container + "/transcripts")
        let capture = HostGitLogCapture()

        await HostGitNotices.$testCapture.withValue(capture) {
            _ = try? await lab.manager.cleanBuildArtifacts(in: victim)
        }

        #expect(capture.notices.count == 1)
        #expect(capture.noticeOrigins == [.user])
        let notice = try #require(capture.notices.first)
        store.presentHostGitNotice(notice, origin: capture.noticeOrigins[0])
        #expect(store.lastError?.hasPrefix("Nucleic stopped running git") == true)
        #expect(store.hostGitNoticeHistory.entries.count == 1)
        #expect(store.hostGitNoticeHistory.entries.first?.isBackground == false)
        // The one-argument form (every existing caller) is the user's.
        let other = try makeNoticeStore(transcripts: lab.repo.container + "/transcripts2")
        other.presentHostGitNotice(notice)
        #expect(other.lastError == store.lastError)
        #expect(other.hostGitNoticeHistory.entries.first?.isBackground == false)
    }

    /// The ten-minute de-duplication applies to both origins, apart: a background refusal at launch does not use up the
    /// ten minutes of the same refusal raised by a call the user starts (the bubble must appear), and a repeat of either
    /// inside the window is still dropped.
    /// Revert (de-dup): the `origin == .background && !once ? "\u{1F}background" : ""` suffix in `HostGitNotices.post`
    /// replaced by "": the user's refusal after the background one is dropped.
    @Test func aBackgroundRefusalNeverHidesTheSameRefusalOfAUserCallInsideTheTenMinutes() async throws {
        let lab = try await RefusalLab.make()
        defer { lab.repo.cleanup() }
        let victim = try await lab.mismatchedChat()
        let store = try makeNoticeStore(transcripts: lab.repo.container + "/transcripts")
        let capture = HostGitLogCapture()

        await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitCallOrigin.background { _ = try? await lab.manager.cleanBuildArtifacts(in: victim) }
            await HostGitCallOrigin.background { _ = try? await lab.manager.cleanBuildArtifacts(in: victim) }
            _ = try? await lab.manager.cleanBuildArtifacts(in: victim)
            _ = try? await lab.manager.cleanBuildArtifacts(in: victim)
        }

        #expect(capture.noticeOrigins == [.background, .user], "got \(capture.noticeOrigins)")
        for (notice, origin) in zip(capture.notices, capture.noticeOrigins) {
            let before = store.lastError
            store.presentHostGitNotice(notice, origin: origin)
            if origin == .background { #expect(store.lastError == before) } else { #expect(store.lastError != nil) }
        }
        #expect(store.hostGitNoticeHistory.entries.count == 2)
    }

    /// The task hops of the wrapped entry points. A task-local reaches `Task {}`, `async let` and task groups, and does
    /// NOT cross `Task.detached`; `HostGitCallOrigin.carrying` re-binds it on the other side (the two detached tasks of
    /// the git recovery pass do exactly that).
    @Test func theOriginSurvivesChildTasksAndCrossesADetachedTaskOnlyWhenCarried() async {
        #expect(HostGitCallOrigin.current == .user)
        await HostGitCallOrigin.background {
            #expect(HostGitCallOrigin.current == .background)
            #expect(await Task { HostGitCallOrigin.current }.value == .background)
            async let viaAsyncLet = HostGitCallOrigin.current
            #expect(await viaAsyncLet == .background)
            let viaGroup = await withTaskGroup(of: HostGitCallOrigin.self) { group in
                group.addTask { HostGitCallOrigin.current }
                var seen: [HostGitCallOrigin] = []
                for await origin in group { seen.append(origin) }
                return seen
            }
            #expect(viaGroup == [.background])
            #expect(await Task.detached { HostGitCallOrigin.current }.value == .user)
            let origin = HostGitCallOrigin.current
            let carried = await Task.detached {
                await HostGitCallOrigin.carrying(origin) { HostGitCallOrigin.current }
            }.value
            #expect(carried == .background)
        }
        #expect(HostGitCallOrigin.current == .user)
    }

    // MARK: - 4: the history

    /// The list keeps the last 20 (the oldest rows dropped, newest first), a repeat of a key updates its count and time
    /// instead of adding a row (and moves it to the top), "Done" zeroes the count of notices not looked at, a new
    /// arrival (or a repeat) counts again, and "Clear" empties the list.
    /// Revert (repeat rule): in `HostGitNoticeHistory.record`, the `if let index = entries.firstIndex(where: { $0.key == key })`
    /// arm removed (every call inserts): the repeat adds a row.
    @Test func theHistoryIsBoundedCountsRepeatsAndIsClearedAndMarkedSeen() {
        let history = HostGitNoticeHistory()
        let t0 = Date(timeIntervalSince1970: 1_000)
        for index in 0..<25 {
            history.record(
                key: "k\(index)", text: "text \(index)", projectName: "p", isBackground: index % 2 == 0,
                at: t0.addingTimeInterval(Double(index)))
        }
        #expect(history.entries.count == HostGitNoticeHistory.capacity)
        #expect(HostGitNoticeHistory.capacity == 20)
        #expect(history.entries.first?.key == "k24")
        #expect(history.entries.last?.key == "k5")
        #expect(history.unseenCount == 20)

        history.markSeen()
        #expect(history.unseenCount == 0)
        #expect(history.entries.count == 20)

        // A repeat inside the list: same row, count 2, the new time, moved to the top, not looked at again.
        history.record(key: "k10", text: "text 10 again", projectName: "p", isBackground: false, at: t0.addingTimeInterval(500))
        #expect(history.entries.count == 20)
        #expect(history.entries.first?.key == "k10")
        #expect(history.entries.first?.count == 2)
        #expect(history.entries.first?.time == t0.addingTimeInterval(500))
        #expect(history.entries.first?.text == "text 10 again")
        #expect(history.entries.filter { $0.key == "k10" }.count == 1)
        #expect(history.unseenCount == 1)
        history.record(key: "k10", text: "text 10 again", projectName: "p", isBackground: false, at: t0.addingTimeInterval(600))
        #expect(history.entries.first?.count == 3)
        #expect(history.entries.count == 20)

        // A new key arrives: one more not looked at; the chat found for a row is attached to it.
        history.record(key: "new", text: "n", projectName: nil, isBackground: true, at: t0.addingTimeInterval(700))
        #expect(history.unseenCount == 2)
        let session = SessionID.generate()
        history.attachChat(key: "new", sessionID: session, title: "a chat")
        #expect(history.entries.first?.chatTitle == "a chat")
        #expect(history.entries.first?.sessionID == session)
        history.attachChat(key: "no such key", sessionID: session, title: "x")  // ignored

        history.markSeen()
        #expect(history.unseenCount == 0)
        history.clear()
        #expect(history.entries.isEmpty)
        #expect(history.unseenCount == 0)
    }

    /// The store keys the rows by the notice's de-duplication key: the same cause raised again after the ten minutes is
    /// ONE row with count 2 (not looked at again), and the same cause as a background and as a user's notice is two rows.
    @Test func theStoreFoldsARepeatedNoticeIntoOneRow() throws {
        let store = try makeNoticeStore(transcripts: NSTemporaryDirectory() + "/nucleic-tests-notice-\(UUID().uuidString)")
        let notice = HostGitNotice(
            kind: .locationRefused, commonDirectory: nil, workTree: nil, redactedKeys: [], verb: "diff",
            detail: "pointer-mismatch")
        store.presentHostGitNotice(notice, origin: .background)
        store.presentHostGitNotice(notice, origin: .background)
        store.presentHostGitNotice(notice, origin: .background)
        #expect(store.hostGitNoticeHistory.entries.count == 1)
        #expect(store.hostGitNoticeHistory.entries.first?.count == 3)
        #expect(store.lastError == nil)
        store.presentHostGitNotice(notice, origin: .user)
        #expect(store.hostGitNoticeHistory.entries.count == 2)
        #expect(store.hostGitNoticeHistory.entries.first?.isBackground == false)
        #expect(store.lastError != nil)
    }

    // MARK: - 5: the hooks notice

    /// The memory itself: one entry per repository, detail and hooks setting; the `global` detail has a key of its own;
    /// bounded at 500 (the oldest dropped, so the first one is told again); only hashes are stored, never a path.
    @Test func theHooksMemoryIsKeyedBoundedAndStoresNoPath() {
        let defaults = NoticeMemoryDefaults()
        HostGitHooksNoticeMemory.$testDefaults.withValue(HostGitHooksNoticeMemory.Injected(defaults)) {
            let told = { (repo: String, detail: String, setting: String) in
                HostGitHooksNoticeMemory.shouldPost(commonDirectory: repo, workTree: nil, detail: detail, setting: setting)
            }
            #expect(told("/r/.git", "repository", "/hooks/a"))
            #expect(!told("/r/.git", "repository", "/hooks/a"))
            #expect(told("/r/.git", "repository", "/hooks/b"), "a changed hooks setting is told again")
            #expect(told("/r/.git", "global", "/hooks/a"), "the global variant has its own key")
            #expect(!told("/r/.git", "global", "/hooks/a"))
            #expect(told("/other/.git", "repository", "/hooks/a"))
            for index in 0..<600 { _ = told("/many/\(index)/.git", "repository", "x") }
            let stored = defaults.stringArray(forKey: HostGitHooksNoticeMemory.defaultsKey) ?? []
            #expect(stored.count == HostGitHooksNoticeMemory.capacity)
            #expect(HostGitHooksNoticeMemory.capacity == 500)
            #expect(stored.allSatisfy { $0.count == 64 && !$0.contains("/") })
            #expect(told("/r/.git", "repository", "/hooks/a"), "the oldest entries were dropped")
            #expect(!told("/many/599/.git", "repository", "x"), "the newest are kept")
        }
    }

    /// Change 5, end to end through the profile builder: a repository whose config sets `core.hooksPath` posts the
    /// `hooksSkipped` notice at its first profile build, once; a second process lifetime (a fresh in-memory notice state
    /// and a fresh profile folder, the same defaults) does not post it again; a changed hooks path posts it again; a
    /// repository without hooks never posts it.
    /// Revert (5): the `HostGitHooksNoticeMemory.shouldPost(...)` guard in `postOnceNotices` removed: the second
    /// lifetime posts it again.
    @Test func theHooksNoticeIsToldOncePerRepositoryAndHooksSetting() async throws {
        let rig = try HooksRig()
        defer { rig.remove() }
        let hooked = try rig.repository("hooked", hooksPath: "/nonexistent/hooks-one")
        let plain = try rig.repository("plain", hooksPath: nil)
        let defaults = NoticeMemoryDefaults()

        let first = await rig.build([hooked, plain], defaults: defaults)
        #expect(first.notices.filter { $0.kind == .hooksSkipped }.count == 1)
        #expect(first.notices.first { $0.kind == .hooksSkipped }?.detail == "repository")
        #expect(first.notices.first { $0.kind == .hooksSkipped }?.commonDirectory == hooked.commonDirectory)

        let second = await rig.build([hooked, plain], defaults: defaults)
        #expect(second.notices.filter { $0.kind == .hooksSkipped }.isEmpty, "told again at the next launch")

        try rig.git(["config", "core.hooksPath", "/nonexistent/hooks-two"], in: hooked.workTree!)
        let third = await rig.build([hooked, plain], defaults: defaults)
        #expect(third.notices.filter { $0.kind == .hooksSkipped }.count == 1, "a changed hooks setting was not told")

        let fourth = await rig.build([hooked, plain], defaults: defaults)
        #expect(fourth.notices.filter { $0.kind == .hooksSkipped }.isEmpty)
        let stored = defaults.stringArray(forKey: HostGitHooksNoticeMemory.defaultsKey) ?? []
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { $0.count == 64 && !$0.contains("/") })
    }

    /// A profile build made by a background call (the sweeper's first pass, the poll of every project) posts the hooks
    /// notice with origin `background`; the same build as a user's call posts it with origin `user`.
    @Test func theHooksNoticeCarriesTheOriginOfTheCallThatBuiltTheProfile() async throws {
        let rig = try HooksRig()
        defer { rig.remove() }
        let background = try rig.repository("bg", hooksPath: "/nonexistent/hooks-bg")
        let user = try rig.repository("usr", hooksPath: "/nonexistent/hooks-usr")

        let seenBackground = await rig.build([background], defaults: NoticeMemoryDefaults(), origin: .background)
        #expect(seenBackground.notices.filter { $0.kind == .hooksSkipped }.count == 1)
        #expect(seenBackground.origins == [.background])
        let seenUser = await rig.build([user], defaults: NoticeMemoryDefaults(), origin: .user)
        #expect(seenUser.origins == [.user])
    }
}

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

    /// A pointer at another chat's EXISTING admin folder is not a dead folder: git runs, the hardened call refuses it as
    /// before, and because `reconstructLocks` is a launch pass the notice's origin is `background`.
    /// Revert (1+2): the `await HostGitCallOrigin.background { await reconstructLocksPass() }` wrapper replaced by
    /// `await reconstructLocksPass()`: the origin is `user`.
    @Test func aRefusalInTheLockRebuildIsABackgroundNotice() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let setup = try await chats(["healthy", "foreign"], repo: repo)
        let healthyAdmin = try String(contentsOfFile: setup.paths[0] + "/.git", encoding: .utf8)
            .dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        try "gitdir: \(healthyAdmin)\n".write(toFile: setup.paths[1] + "/.git", atomically: true, encoding: .utf8)
        let capture = HostGitLogCapture()

        await HostGitNotices.$testCapture.withValue(capture) { await setup.store.reconstructLocks() }

        #expect(capture.notices.count == 1, "got \(capture.notices)")
        #expect(capture.notices.first?.detail == "pointer-mismatch")
        #expect(capture.noticeOrigins == [.background])
        #expect(await holders(setup.store) == [setup.ids[0]])
    }

    /// Change 1, the carried hop: the git recovery pass runs under the background origin and re-binds it inside its two
    /// `Task.detached` tasks. A notice posted from inside the second (the staging sweep, reached through the test hook the
    /// pass already has) arrives as `background`.
    /// Revert (hop): `HostGitCallOrigin.carrying(origin) { … }` removed from the staging sweep's detached task: `user`.
    @Test func aNoticeFromTheRecoveryPassesDetachedSweepIsBackground() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo: repo)
        let capture = HostGitLogCapture()
        let notice = HostGitNotice(
            kind: .locationRefused, commonDirectory: nil, workTree: nil, redactedKeys: [], verb: "diff",
            detail: "pointer-mismatch")
        // A detached task has no task-locals: the hook binds the capture itself, and nothing else.
        let hook: @Sendable (Bool) -> Void = { _ in
            HostGitNotices.$testCapture.withValue(capture) { HostGitNotices.post(notice) }
        }

        await AppStore.GitRecoveryTestHooks.$testSweepSawRecoveryItems.withValue(hook) {
            await store.recoverInterruptedGitOperations()
        }

        #expect(capture.noticeOrigins == [.background], "got \(capture.noticeOrigins)")
    }
}
#endif
