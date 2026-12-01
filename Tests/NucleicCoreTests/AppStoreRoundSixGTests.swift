// H3 landing 1, round 6g, W5 (.orchestra-notes/h3-6g-w5.md): the store's set-ups remove only what their own set-up made,
// by the identity taken when they made it, and never after a thrown set-up (review RA, RA6f-1; review RD, RD6f-9 c;
// H3-D141 revised); a project move decides which worktrees it repairs before anything is copied, with no link an agent made
// deciding it, and stops when git's list cannot be read or a chat's worktree folder is not plain (review RD, RD6f-2,
// RD6f-3; H3-D137 revised); a move whose record a racing whole-row save put back sets its new location again and completes
// (RD6f-5, H3-D144). Through the store's own entry points (`addClonedProject`, `createProject`, `moveProject`), plus the
// helper the set-ups share. Temporary folders only (a scratch folder per test, the `GitTestRepo` fixtures, the traits'
// data root and control base); never the user's home, data root or control base. Trust, policy and hooks are task-local.
// Each test names what it fails without. POSIX only: links and `realpath`.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaProtocol
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

// MARK: - RA6f-1, RD6f-9 c: set-ups

@MainActor
@Suite("H3 round 6g (W5): a set-up removes only its own folder", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct AppStoreRoundSixGTests {
    /// RA6f-1 (the caller's side): a clone into a folder inside an agent-writable root (staged) is refused because the
    /// destination's name holds a folder that is not the clone's (here: a marker folder put there right before the move,
    /// as another set-up that won the name, or an agent, would). The runner throws M31; the store must remove NOTHING: the
    /// marker folder and its file survive, no project is registered, and the text carries no kept-leftover sentence (the
    /// folder is someone else's, not a leftover of this set-up). Fails with the thrown-clone path of `addClonedProject`
    /// calling `removeSetupLeftover` on the destination again (round 6f: it deleted the winner's folder).
    @Test func aRefusedCloneNeverRemovesTheDestination() async throws {
        let scratch = try W5GScratch()
        defer { scratch.remove() }
        let agent = try scratch.directory("agent")
        let parent = try scratch.directory("agent/clones")
        let destination = parent + "/repo"
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])
        let fill: @Sendable (String) -> Void = { finalPath in
            guard HostPathBytes.lastComponent(finalPath) == "repo" else { return }
            try? FileManager.default.createDirectory(atPath: finalPath, withIntermediateDirectories: true)
            // Integration 6c (class T): since round 6h (X6g-4) the placeholder at the name is mode 0500; an agent (the
            // same user) makes it writable first, as it can, then fills it.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: finalPath)
            try? Data("someone else's folder\n".utf8).write(to: URL(fileURLWithPath: finalPath + "/marker.txt"))
        }

        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let source = try await GitTestRepo()  // folder name `repo`, outside every root
            defer { source.cleanup() }
            let store = w5gStore(scratch)
            let project = await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                await HostGitTrust.$override.withValue(trust) {
                    await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                        await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(fill) {
                            await store.addClonedProject(
                                name: "w5g refused", gitURL: source.root, nucleicControl: false,
                                destinationParent: parent)
                        }
                    }
                }
            }
            #expect(project == nil)
            let text = try #require(store.lastError)
            #expect(!text.contains(HostGitRefusal.setupLeftoverKeptText(path: destination)))
            #expect(store.projects.isEmpty)
        }
        #expect(try String(contentsOfFile: destination + "/marker.txt", encoding: .utf8) == "someone else's folder\n")
    }

    /// RA6f-1 / RD6f-9 c, the helper: the identity is taken of the set-up's own folder; then that folder is moved away and
    /// another folder (with a file) takes the name, as a concurrent set-up's would. The removal by the first identity
    /// keeps the other folder, says so (false, one log line, no path), and leaves the moved folder alone; by the other
    /// folder's own identity it is removed. Fails with the identity test removed (the helper removing whatever real
    /// folder is at the name, as round 6f did).
    @Test func aLeftoverIsRemovedOnlyByItsOwnIdentity() throws {
        let scratch = try W5GScratch()
        defer { scratch.remove() }
        let parent = try scratch.directory("plain")
        let destination = parent + "/repo"
        try scratch.directory("plain/repo/.git")
        let made = try #require(AppStore.setupFolderIdentity(destination))

        try FileManager.default.moveItem(atPath: destination, toPath: parent + "/ours-moved-away")
        try scratch.directory("plain/repo")
        try Data("the winner's clone\n".utf8).write(to: URL(fileURLWithPath: destination + "/winner.txt"))
        let capture = HostGitLogCapture()
        let removed = HostGitNotices.$testCapture.withValue(capture) {
            AppStore.removeSetupLeftover(destination, expected: made)
        }
        #expect(!removed)
        #expect(try String(contentsOfFile: destination + "/winner.txt", encoding: .utf8) == "the winner's clone\n")
        #expect(FileManager.default.fileExists(atPath: parent + "/ours-moved-away/.git"))
        #expect(capture.lines.contains { $0.line == "hostgit.setup.leftover kept=yes reason=not-the-folder" })
        #expect(!capture.lines.contains { $0.line.contains(scratch.base) })

        let winner = try #require(AppStore.setupFolderIdentity(destination))
        #expect(winner != made)
        let removedNow = HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            AppStore.removeSetupLeftover(destination, expected: winner)
        }
        #expect(removedNow)
        #expect(!FileManager.default.fileExists(atPath: destination))

        // What has no identity: nothing at the name, a link at the name.
        #expect(AppStore.setupFolderIdentity(destination) == nil)
        try FileManager.default.createSymbolicLink(atPath: destination, withDestinationPath: parent + "/ours-moved-away")
        #expect(AppStore.setupFolderIdentity(destination) == nil)
    }

    /// `createProject` makes its folder exclusively and keeps it: a plain project without git is an EMPTY folder, which
    /// must stay after the call (a `makeChild` reservation would remove it when released). A second project of the same
    /// name is refused with today's text and the folder keeps what the user put in it. A pin.
    @Test func aCreateOfATakenNameIsRefused() async throws {
        let scratch = try W5GScratch()
        defer { scratch.remove() }
        let parent = try scratch.directory("parent")
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = w5gStore(scratch)
            let created = await store.createProject(
                name: "w5g plain", parentDir: parent, nucleicControl: false, initGitRepo: false)
            let project = try #require(created)
            #expect(store.lastError == nil)
            var isFolder: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: project.rootPath, isDirectory: &isFolder))
            #expect(isFolder.boolValue)
            #expect(try FileManager.default.contentsOfDirectory(atPath: project.rootPath).isEmpty)

            try Data("mine\n".utf8).write(to: URL(fileURLWithPath: project.rootPath + "/keep.txt"))
            let again = await store.createProject(
                name: "w5g plain", parentDir: parent, nucleicControl: false, initGitRepo: false)
            #expect(again == nil)
            #expect(store.lastError == "Can't create: \u{201C}\(project.rootPath)\u{201D} already exists.")
            #expect(try String(contentsOfFile: project.rootPath + "/keep.txt", encoding: .utf8) == "mine\n")
            #expect(store.projects.count == 1)
        }
    }
}

// MARK: - RD6f-2, RD6f-3, RD6f-5: a move

@MainActor
@Suite("H3 round 6g (W5): a move decides its repairs before the copy and ends coherent", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixGMoveTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// RD6f-2 (the review's scenario): in a sandboxed project (its folder an agent-writable root), a chat's recorded
    /// worktree folder was replaced by a link to a folder of the user's outside every root, and an admin entry naming
    /// that folder's `.git` was planted. The move stops before anything is copied (M46b), the user's folder gets no
    /// `.git`, the original is intact and the project stays where it was. Fails today (round 6f's canonical filter: the
    /// link resolved, the planted entry matched, `<users-own>/.git` was written); and with the link-free open in step 1
    /// removed (the move then completes, no M46b).
    @Test func aRecordedWorktreeThatIsALinkStopsTheMove() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5gRealPath(repo.root)
        let victim = w5gRealPath(repo.container) + "/users-own"
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: victim + "/notes.txt"))
        let chat = root + "/.nucleic/worktrees/w5g-chat"
        try FileManager.default.createDirectory(atPath: chat, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: chat, toPath: root + "/.nucleic/worktrees/w5g-chat-aside")
        try FileManager.default.createSymbolicLink(atPath: chat, withDestinationPath: victim)
        let admin = root + "/.git/worktrees/planted"
        try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
        try Data((victim + "/.git\n").utf8).write(to: URL(fileURLWithPath: admin + "/gitdir"))
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))
        try Data("../..\n".utf8).write(to: URL(fileURLWithPath: admin + "/commondir"))

        let store = w5gMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5g link", rootPath: root, defaultBranch: "main"))
        try await store.database.saveSession(Session(
            id: SessionID(rawValue: "w5g-chat-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project.id,
            backend: .claudeCode, title: "w5g chat", worktreePath: chat, branch: "nucleic/w5g-chat",
            transcriptPath: repo.container + "/w5g-chat.jsonl", createdAt: Self.now, updatedAt: Self.now))
        var sandboxed = project
        sandboxed.sandbox = ProjectSandbox(enabled: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [sandboxed], controlBase: ProjectCloner.controlBase,
            sessionsRoot: w5gRealPath(repo.container) + "/sessions")
        let destParent = w5gRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)

        await HostGitTrust.$override.withValue(trust) {
            await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
            }
        }

        #expect(store.lastError == AppStore.moveWorktreeNotPlainText(projectName: "w5g link"))
        #expect(!FileManager.default.fileExists(atPath: destParent + "/repo"))
        #expect(!FileManager.default.fileExists(atPath: victim + "/.git"))
        #expect(try String(contentsOfFile: victim + "/notes.txt", encoding: .utf8) == "mine\n")
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect(store.project(project.id)?.rootPath == root)
    }

    /// Round 6h (class T; review Z, Z6g-17, H3-D165; restates round 6g's `anUnreadableWorktreeListStopsTheMoveBeforeTheCopy`,
    /// whose M46a outcome the plan removes): an admin entry whose `gitdir` holds a byte that is not UTF-8 makes git's `-z`
    /// list unreadable, and git's list is no longer a gate: the repair finds the recorded chat's own entry itself. The move
    /// completes: no error, the project at the new place, the original removed, and the recorded chat's worktree relinked to
    /// the moved repository (its `.git` names `<new>/.git/worktrees/w5g-chat`). Fails with the listing gate back in
    /// `runMove` (M46a). DEPENDS on the follow-up change of `ProjectRelocator.verify` (an unreadable list falls back to a
    /// per-path check): until it lands this test fails at verify ("Move failed; …" with the list's error), which is not a
    /// fault of `runMove`. `AppStoreRoundSixHMoveTests.anUnreadableWorktreeListWithNoChatNoLongerStopsTheMove` is the
    /// proof that stands on `runMove` alone.
    @Test func anUnreadableWorktreeListNoLongerStopsTheMove() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5gRealPath(repo.root)
        let chat = root + "/.nucleic/worktrees/w5g-chat"
        try FileManager.default.createDirectory(atPath: root + "/.nucleic/worktrees", withIntermediateDirectories: true)
        _ = try await repo.run(["worktree", "add", "-b", "nucleic/w5g-chat", chat])
        let admin = root + "/.git/worktrees/w5g-bad"
        try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
        let gitdir = Array((w5gRealPath(repo.container) + "/w5g-").utf8) + [0xFF] + Array("/.git\n".utf8)
        try Data(gitdir).write(to: URL(fileURLWithPath: admin + "/gitdir"))
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))
        try Data("../..\n".utf8).write(to: URL(fileURLWithPath: admin + "/commondir"))

        let store = w5gMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5g list", rootPath: root, defaultBranch: "main"))
        try await store.database.saveSession(Session(
            id: SessionID(rawValue: "w5g-chat-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project.id,
            backend: .claudeCode, title: "w5g chat", worktreePath: chat, branch: "nucleic/w5g-chat",
            transcriptPath: repo.container + "/w5g-chat.jsonl", createdAt: Self.now, updatedAt: Self.now))
        let destParent = w5gRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError == nil)
        #expect(store.lastError != AppStore.moveListingFailedText(projectName: "w5g list"))
        #expect(store.project(project.id)?.rootPath == newRoot)
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
        #expect(!FileManager.default.fileExists(atPath: root))
        let pointer = try String(
            contentsOfFile: newRoot + "/.nucleic/worktrees/w5g-chat/.git", encoding: .utf8)
        #expect(pointer.contains(newRoot + "/.git/worktrees/w5g-chat"))
    }

    /// RD6f-5 (restates round 6f's `aSaveThatPutsTheOldPlaceBackKeepsTheOriginal`, class T): a whole-row save that puts the
    /// old place back lands during the move (written straight to the database in the window after the move's save and
    /// before its reload: a save already in flight, or a peer's). The move sets the two location columns to the new place
    /// again and completes: the row and the store name the new root, the save's other fields stay, the original is
    /// removed, and no error is shown. Fails with the re-assert branch of step 7 removed (keep the original and M44, as
    /// round 6f did).
    /// Round 6h (Z6g-16): the re-assert is now the conditional `setProjectLocation(id:expectedRoots:rootPath:worktreeBase:
    /// previousWorktreeBase:)`; the racing save wrote the row's own old spelling (`project.rootPath`), one of the expected
    /// roots, so it reads `.changed` and the outcome is the same. Unchanged assertions.
    @Test func aSaveThatPutsTheOldPlaceBackIsUndone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = w5gMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5g stale", rootPath: repo.root, defaultBranch: "main"))
        let destParent = (repo.container as NSString).appendingPathComponent("relocated")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = (destParent as NSString).appendingPathComponent("repo")
        let oldRoot = GitWorktreeManager.canonical(project.rootPath)

        let mover = Task { await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent)) }
        let inWindow = await w5gAwaitMovePhase(store, project.id, "Finishing up…")
        try #require(inWindow)
        var racing = project  // the row as it was before the move (the old place), with an edit of its own
        racing.setupScript = "w5g racing edit"
        try await store.database.saveProject(racing)
        await mover.value

        #expect(store.lastError == nil)
        let row = try #require(try await store.database.loadProjects().first { $0.id == project.id })
        #expect(row.rootPath == newRoot)
        #expect(row.setupScript == "w5g racing edit")
        #expect(store.project(project.id)?.rootPath == newRoot)
        #expect(!FileManager.default.fileExists(atPath: oldRoot))
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
    }
}

// MARK: - Helpers

/// A temporary folder in `realpath`'s spelling, removed by the test.
private struct W5GScratch {
    let base: String

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-6g-w5-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        base = w5gRealPath(made.path)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = path(relative)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private func w5gRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A store over an in-memory database, with an idle backend and transcripts in the scratch folder.
@MainActor
private func w5gStore(_ scratch: W5GScratch) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: scratch.path("transcripts"), isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A store for a move of `repo`'s project (as `AppStoreMoveTests` builds one), with an idle backend.
@MainActor
private func w5gMoveStore(_ repo: GitTestRepo) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil),
        worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
        transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("transcripts"))
    ) { _ in ScriptedBackend { _, _ in } }
}

/// Waits, one main-actor turn at a time (`Task.yield`), until the move of `id` reports `phase`; false when the move ended
/// first or after 20 seconds. Between two looks the move runs at most one stretch up to its next suspension, so the first
/// look that sees "Finishing up…" finds the move suspended in its reload's database read (after its save, before the
/// store reloads the project). As round 6f's `w5AwaitMovePhase`.
@MainActor
private func w5gAwaitMovePhase(_ store: AppStore, _ id: ProjectID, _ phase: String) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    var started = false
    while ContinuousClock.now < deadline {
        if let current = store.moves[id] {
            started = true
            if current.phase == phase { return true }
        } else if started {
            return false
        }
        await Task.yield()
    }
    return false
}
#endif
