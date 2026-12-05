// H3 landing 1, round 6f, W5 (.orchestra-notes/h3-6f-w5.md): the store's set-up leftovers removed only through
// descriptors (RA S2-6, H3-D141), a move that repairs only worktrees Nucleic records (RB-5, H3-D137) and keeps the new
// location against an edit made during it (RC-7), the resuscitation's branch restore that adds its worktree through
// descriptors (RC-6), and the remember-refusal text (RC-15). Temporary folders only (a scratch folder per test, the
// `GitTestRepo` fixtures, the traits' data root and control base); never the user's home, data root or control base.
// No process-wide state is set by a test: trust and log capture are task-local. Each test names what it fails without.
// POSIX only: links and `realpath`.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

// MARK: - RA S2-6 and RC-15: no store, or a store over an in-memory database

@MainActor
@Suite("H3 round 6f (W5): set-up leftovers and the remember-refusal text", .serialized, .isolatedContainerSettings)
struct AppStoreRoundSixFTests {
    /// RA S2-6: a set-up's destination below a folder an agent replaced by a link to another folder of the user's (inside
    /// a sandboxed project's root, an agent-writable root). The leftover's removal must not reach through the link: the
    /// victim's folder of the same name stays, and so does the link. Fails with the helper's body back to
    /// `try? FileManager.default.removeItem(atPath: destination)` (the path follows the parent link and deletes the victim).
    @Test func aFailedCloneNeverDeletesThroughALink() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        let victim = try scratch.directory("users-own")
        try scratch.directory("users-own/repo")
        try Data("the user's work\n".utf8).write(to: URL(fileURLWithPath: victim + "/repo/keep.txt"))
        try FileManager.default.createSymbolicLink(atPath: root + "/clones", withDestinationPath: victim)
        let trust = scratch.snapshot([w5SandboxedProject(root: root)])
        let capture = HostGitLogCapture()
        // Round 6g (class T: the new signature): even the victim folder's own identity does not let the removal reach
        // through the linked parent.
        let victimIdentity = try #require(HostGitHeldDirectory.identity(atPath: victim + "/repo"))

        let removed = HostGitTrust.$override.withValue(trust) {
            HostGitNotices.$testCapture.withValue(capture) {
                AppStore.removeSetupLeftover(root + "/clones/repo", expected: victimIdentity)
            }
        }
        #expect(!removed)
        #expect(FileManager.default.fileExists(atPath: victim + "/repo/keep.txt"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: root + "/clones")) == victim)
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.setup.leftover kept=yes") })
        // No path in the log line.
        #expect(!capture.lines.contains { $0.line.contains(scratch.base) })
    }

    /// The destination itself replaced by a link: the link is not a folder the set-up made, so nothing is removed (neither
    /// the link nor what it names). A pin (a by-path removal unlinked only the link).
    @Test func aLinkAtTheDestinationIsKept() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let parent = try scratch.directory("plain")
        let victim = try scratch.directory("users-own")
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: victim + "/keep.txt"))
        try FileManager.default.createSymbolicLink(atPath: parent + "/repo", withDestinationPath: victim)
        // Round 6g (class T: the new signature): the identity of what the link names does not make the link removable.
        let victimIdentity = try #require(HostGitHeldDirectory.identity(atPath: victim))
        let removed = HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            AppStore.removeSetupLeftover(parent + "/repo", expected: victimIdentity)
        }
        #expect(!removed)
        #expect(FileManager.default.fileExists(atPath: victim + "/keep.txt"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: parent + "/repo")) == victim)
    }

    /// The honest case: a half-made set-up folder (nested folders and files) outside every root is removed completely,
    /// its parent kept; a missing destination is no error. A pin that the descriptor removal does the old job.
    @Test func anHonestLeftoverIsRemoved() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let parent = try scratch.directory("plain")
        try scratch.directory("plain/repo/.git/objects/pack")
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: parent + "/repo/.git/HEAD"))
        try Data("partial\n".utf8).write(to: URL(fileURLWithPath: parent + "/repo/README.md"))
        // Round 6g (class T: the new signature): the set-up's own folder, by the identity taken of it; nothing at the name
        // and no parent are no error either (any identity: nothing is there to compare).
        let made = try #require(AppStore.setupFolderIdentity(parent + "/repo"))
        let unused = SessionFileOpen.Identity(device: 0, inode: 0)
        let results = HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            [
                AppStore.removeSetupLeftover(parent + "/repo", expected: made),
                AppStore.removeSetupLeftover(parent + "/never-made", expected: unused),
                AppStore.removeSetupLeftover(scratch.path("no-such-parent/repo"), expected: unused),
            ]
        }
        #expect(results == [true, true, true])
        #expect(!FileManager.default.fileExists(atPath: parent + "/repo"))
        #expect(FileManager.default.fileExists(atPath: parent))
    }

    /// Through the store: a clone that fails (a source that does not exist) into a plain parent registers nothing and
    /// leaves nothing at the destination. A pin of the call sites.
    @Test func aFailedCloneThroughTheStoreLeavesNothing() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let parent = try scratch.directory("plain")
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try w5MakeStore(scratch)
            let project = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                await store.addClonedProject(
                    name: "w5 clone", gitURL: scratch.path("missing-source"), nucleicControl: false,
                    destinationParent: parent)
            }
            #expect(project == nil)
            #expect(store.lastError != nil)
            #expect(!FileManager.default.fileExists(atPath: parent + "/missing-source"))
            #expect(store.projects.isEmpty)
        }
    }

    /// RC-15 (M43): the refusal names the data folder not being one Nucleic can trust as a cause (the store refuses to
    /// write there and a banner says so). Fails with the old text.
    @Test func theRememberRefusalNamesAnUntrustedFolder() {
        let moving = AppStore.hostGitRememberRefusedText(projectName: "w5 project", moving: true)
        #expect(moving == "Nucleic didn't move \u{201C}w5 project\u{201D}: it couldn't first save, in its own data "
            + "folder, that this project's folders are ones agents can write (the disk may be full, that folder can't be "
            + "written, or it isn't one Nucleic can trust, which a banner then says). Nothing was changed. Try again; if "
            + "it keeps failing, check the free space and the permissions of Nucleic's data folder.")
        let removing = AppStore.hostGitRememberRefusedText(projectName: "  ", moving: false)
        #expect(removing.hasPrefix("Nucleic didn't remove this project: "))
        #expect(removing.contains("or it isn't one Nucleic can trust, which a banner then says"))
    }
}

// MARK: - RB-5 and RC-7: a move

@MainActor
@Suite("H3 round 6f (W5): a move repairs only recorded worktrees and keeps the new location", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixFMoveTests {
    /// RB-5: an admin entry planted in the project's `.git/worktrees` names a folder of the user's outside the project
    /// (git lists it). No chat records it, so the move does not repair it: no `.git` is written there, and the move
    /// succeeds. Fails with the filter removed: the repair writes `<victim>/.git` (or, refused, fails the move).
    @Test func aMoveRepairsOnlyRecordedWorktrees() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let victim = (repo.container as NSString).appendingPathComponent("users-own")
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: victim + "/notes.txt"))
        let admin = repo.root + "/.git/worktrees/planted"
        try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
        try Data((w5RealPath(victim) + "/.git\n").utf8).write(to: URL(fileURLWithPath: admin + "/gitdir"))
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))
        try Data("../..\n".utf8).write(to: URL(fileURLWithPath: admin + "/commondir"))

        let store = w5MakeMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5 move", rootPath: repo.root, defaultBranch: "main"))
        let destParent = (repo.container as NSString).appendingPathComponent("relocated")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError == nil)
        #expect(!FileManager.default.fileExists(atPath: victim + "/.git"))
        #expect(FileManager.default.fileExists(atPath: victim + "/notes.txt"))
        #expect(store.project(project.id)?.rootPath == (destParent as NSString).appendingPathComponent("repo"))
    }

    /// RC-7 (b): an edit built from the store's copy of the project after the move's save and before its reload (the
    /// settings sheet's save, `updateProject`) carries the new location: the row stays at the new root, the original is
    /// removed, no error. Fails with the in-memory update after the save removed: the edit saves the old root back (the
    /// row ends at the old place; with (c) the original is kept and M44 is set).
    @Test func anUpdateDuringAMoveKeepsTheNewFolder() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = w5MakeMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5 edit", rootPath: repo.root, defaultBranch: "main"))
        let destParent = (repo.container as NSString).appendingPathComponent("relocated")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = (destParent as NSString).appendingPathComponent("repo")

        let mover = Task { await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent)) }
        // The window: the move's save has returned and its reload is suspended in the database read.
        let inWindow = await w5AwaitMovePhase(store, project.id, "Finishing up…")
        try #require(inWindow)
        var edited = try #require(store.project(project.id))
        edited.name = "w5 edited during the move"
        await store.updateProject(edited, publishShared: false)
        await mover.value

        #expect(store.lastError == nil)
        let row = try #require(try await store.database.loadProjects().first { $0.id == project.id })
        #expect(row.rootPath == newRoot)
        #expect(row.name == "w5 edited during the move")
        #expect(!FileManager.default.fileExists(atPath: GitWorktreeManager.canonical(repo.root)))
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
    }

    // RC-7 (c)'s `aSaveThatPutsTheOldPlaceBackKeepsTheOriginal` (the original kept, M44 as round 6f worded it) is
    // restated by round 6g (review RD, RD6f-5; H3-D144; class T: the plan changes the behaviour) as
    // `AppStoreRoundSixGMoveTests.aSaveThatPutsTheOldPlaceBackIsUndone`: the move sets its new location again (the two
    // location columns only) and completes; M44a/M44b only when that cannot be confirmed.
}

// MARK: - RC-6: the resuscitation's restore from the remote

@Suite("H3 round 6f (W5): a branch restored from the remote is added through descriptors", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust, .localGitTransport)
struct AppStoreRoundSixFRestoreTests {
    /// The honest case: the peer's pushed branch is fetched and checked out in a new worktree below the project's
    /// `.nucleic/worktrees`, on a new local branch of that name, based at its merge base with the default branch.
    @Test func aPushedBranchIsRestoredIntoANewWorktree() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let bare = try await repo.addBareRemote()
        // Landing 1b, class T (setup only): the project is governed by the origin pin, so its pin is the bare remote.
        let pinned = try pinRegisterForExistingRepository(root: repo.root, address: "file://" + bare)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: pinned) }
        #expect(try await repo.plain(["push", "-q", "origin", "main:refs/heads/w5-resumed"]) == 0)
        let head = try await repo.revParse("HEAD")
        let worktree = URL(fileURLWithPath: repo.root + "/.nucleic/worktrees/w5-resumed", isDirectory: true)

        let restored = try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: repo.root, isDirectory: true), branch: "w5-resumed", worktree: worktree,
            defaultBranch: "main")
        let staged = try #require(restored)
        #expect(staged.branch == "w5-resumed")
        #expect(staged.baseSHA == head)
        #expect(staged.path == worktree)
        #expect(repo.read("README.md", in: worktree.path) == "# test repo\n")
        #expect(try await repo.revParse("HEAD", in: worktree.path) == head)
        // A branch name a peer may not hand in, and a branch the remote does not have: nil, nothing added.
        #expect(try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: repo.root, isDirectory: true), branch: "-w5", worktree: worktree,
            defaultBranch: "main") == nil)
        // Integration 6a (finding S-T): the fetch of a missing branch dies at once; git's clean-up ends its upload-pack
        // with SIGTERM, which the runner's child must not inherit as ignored (it waited for the 600 s timeout).
        let absentStarted = ContinuousClock.now
        #expect(try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: repo.root, isDirectory: true), branch: "w5-absent",
            worktree: URL(fileURLWithPath: repo.root + "/.nucleic/worktrees/w5-absent", isDirectory: true),
            defaultBranch: "main") == nil)
        #expect(ContinuousClock.now - absentStarted < .seconds(10))
        #expect(!FileManager.default.fileExists(atPath: repo.root + "/.nucleic/worktrees/w5-absent"))
    }

    /// RC-6: an agent replaced the project's `.nucleic/worktrees` by a link to another folder of the user's. The restore
    /// is refused, and nothing appears in that folder. Fails with the helper's `WorktreeFolders.addWorktree` call back to
    /// the by-path `git.checked(["worktree", "add", "-b", branch, "--end-of-options", worktree.path, remote], in:
    /// root.path)`: git follows the link and checks the peer's branch out into the user's folder.
    @Test func aRestoreFromRemoteNeverAddsThroughALink() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        try await repo.addBareRemote()
        #expect(try await repo.plain(["push", "-q", "origin", "main:refs/heads/w5-resumed"]) == 0)
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let victim = try scratch.directory("users-own")
        try FileManager.default.createDirectory(atPath: repo.root + "/.nucleic", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: repo.root + "/.nucleic/worktrees", withDestinationPath: victim)

        var restored: TransferStagedWorktree?
        do {
            restored = try await AppStore.restoreBranchFromRemote(
                root: URL(fileURLWithPath: repo.root, isDirectory: true), branch: "w5-resumed",
                worktree: URL(fileURLWithPath: repo.root + "/.nucleic/worktrees/w5-resumed", isDirectory: true),
                defaultBranch: "main")
        } catch {
            restored = nil
        }
        #expect(restored == nil)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: victim)) ?? ["unreadable"]).isEmpty)
    }
}

// MARK: - Helpers

/// A temporary folder in `realpath`'s spelling, removed by the test.
private struct W5Scratch {
    let base: String

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-6f-w5-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        base = w5RealPath(made.path)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = path(relative)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A snapshot of `projects` with a control base and sessions root of this folder's own.
    func snapshot(_ projects: [Project]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot.make(projects: projects, controlBase: path("control"), sessionsRoot: path("sessions"))
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private func w5RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func w5SandboxedProject(root: String) -> Project {
    var project = Project(name: "w5", rootPath: root, defaultBranch: "main")
    project.sandbox = ProjectSandbox(enabled: true)
    return project
}

/// A store over an in-memory database, with an idle backend and transcripts in the scratch folder.
@MainActor
private func w5MakeStore(_ scratch: W5Scratch) throws -> AppStore {
    AppStore(
        database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: scratch.path("transcripts"), isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A store for a move of `repo`'s project (as `AppStoreMoveTests` builds one), with an idle backend.
@MainActor
private func w5MakeMoveStore(_ repo: GitTestRepo) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil),
        worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
        transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("transcripts"))
    ) { _ in ScriptedBackend { _, _ in } }
}

/// Waits, one main-actor turn at a time (`Task.yield`), until the move of `id` reports `phase`; false when the move ended
/// first or after 20 seconds. Between two looks the move runs at most one stretch up to its next suspension, so the first
/// look that sees "Finishing up…" finds the move suspended in its reload's database read (`loadProjects`'s first await,
/// before it assigns anything): after its save, before the store reloads the project.
@MainActor
private func w5AwaitMovePhase(_ store: AppStore, _ id: ProjectID, _ phase: String) async -> Bool {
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
