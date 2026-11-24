// H3 fix round 6e, E4 (.orchestra-notes/h3-6e-e4.md): the worktree folder is no longer mounted separately and the mount
// list is built by a pure function (items 1 and 7, review C-1 and C-15), one spelling for an agent's paths (item 5,
// C-12), the settings sheet and the save path never storing nil over a sandbox value (item 2, C-3 and C-7), the
// remembered roots made durable before a deletion or a move and the leased lanes' folder remembered once (item 4, C-6,
// C-10, C-13). Temporary folders only (a fresh data root per test that writes one); nothing starts a container or a
// VM. POSIX only: links, permissions and `realpath`.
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

@MainActor
@Suite("H3 round 6e (E4): mounts, spellings, sandbox values, remembered roots", .serialized,
    .isolatedContainerSettings)
struct AppStoreRoundSixETests {
    // MARK: - Item 1 and 7: the worktree folder is not mounted separately; the list is built by a pure function

    /// Review C-1: with the default worktree folder (`<root>/.nucleic/worktrees`) a per-session container mounts exactly
    /// one source for the project, its root, and the session's own home as before; the base is still checked. Fails
    /// before this round: `checkedProjectMounts` returned the base and `containerSpec` mounted it as a second source.
    @Test func theDefaultWorktreeFolderIsNotMountedSeparately() throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        try scratch.directory("code/project/.nucleic/worktrees/s1")
        let home = try scratch.directory("sessions/s1/claude-home")
        let project = e4Project(root: root)
        let trust = scratch.snapshot([project])

        let checked = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        #expect(checked.root == e4RealPath(root))
        #expect(checked.base == nil)
        #expect(checked.checkedBase == e4RealPath(root) + "/.nucleic/worktrees")
        let mounts = try #require(SessionController.chatContainerMounts(
            projectMounts: checked, shared: false, controlBase: "", sessionsDir: "", sessionHome: home,
            plugins: nil, sharesPlugins: false))
        #expect(mounts.map(\.host) == [e4RealPath(root), home])
        #expect(mounts.allSatisfy { !$0.readOnly })
        // No source lies below the project root: nothing the project's agents can replace is opened by the engine.
        #expect(!mounts.contains { HostPathBytes.isStrictlyInside($0.host, root: e4RealPath(root)) })
        // The root is placed at the spelling the store compares an agent's paths with.
        #expect(mounts[0].container == GitWorktreeManager.canonical(e4RealPath(root)))
    }

    /// The review's sequence after the check: the worktree folder is replaced by a link to another folder of the
    /// user's. The mount list built at the check holds no source at or below `.nucleic`, so an in-place restart that
    /// re-opens the stored list opens the root only, never the link's target (which the separate mount's path would
    /// now resolve to: asserted first). The next turn's check refuses.
    @Test func aLinkSwappedInForTheWorktreeFolderChangesNothingInTheMountList() throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        try scratch.directory("code/project/.nucleic/worktrees/s1")
        let other = try scratch.directory("code/users-own")
        let home = try scratch.directory("sessions/s1/claude-home")
        let project = e4Project(root: root)
        let trust = scratch.snapshot([project])
        let checked = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        let mounts = try #require(SessionController.chatContainerMounts(
            projectMounts: checked, shared: false, controlBase: "", sessionsDir: "", sessionHome: home,
            plugins: nil, sharesPlugins: false))

        try FileManager.default.moveItem(
            atPath: root + "/.nucleic/worktrees", toPath: root + "/.nucleic/worktrees-moved")
        try FileManager.default.createSymbolicLink(atPath: root + "/.nucleic/worktrees", withDestinationPath: other)
        // What a separate mount of the base would open by its path now: the other folder.
        #expect(e4RealPath(project.resolvedWorktreeBase) == e4RealPath(other))
        // The stored list names no source at or below `.nucleic`, and none that resolves to the other folder.
        #expect(!mounts.contains { HostPathBytes.isInside($0.host, root: e4RealPath(root) + "/.nucleic") })
        #expect(!mounts.contains { e4RealPath($0.host) == e4RealPath(other) })
        #expect(mounts.map(\.host) == [e4RealPath(root), home])
        // And the next turn is refused by the check (round 6d's refusal, kept).
        #expect(SessionController.checkedProjectMounts(project, shared: false, trust: trust) == nil)
    }

    /// A worktree folder configured OUTSIDE the project is still mounted, as checked (its own anchor), after the root.
    @Test func aWorktreeFolderOutsideTheProjectIsStillMounted() throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        let trees = try scratch.directory("trees")
        let home = try scratch.directory("sessions/s1/claude-home")
        let project = e4Project(root: root, worktreeBase: trees)
        let trust = scratch.snapshot([project])
        let checked = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        // Integration round 5a (class F): a worktree folder configured outside the project holds one folder per project,
        // `<base>/<repoSlug>` (`Project.resolvedWorktreeBase`, unchanged by this landing): that folder is what is checked.
        let base = e4RealPath(trees) + "/" + project.repoSlug
        #expect(checked.base == base)
        let mounts = try #require(SessionController.chatContainerMounts(
            projectMounts: checked, shared: false, controlBase: "", sessionsDir: "", sessionHome: home,
            plugins: nil, sharesPlugins: false))
        #expect(mounts.map(\.host) == [e4RealPath(root), base, home])
        // The shared Control layout mounts such a base too (its control base and sessions folder first).
        let shared = try #require(SessionController.checkedProjectMounts(project, shared: true, trust: trust))
        let sharedMounts = try #require(SessionController.chatContainerMounts(
            projectMounts: shared, shared: true, controlBase: scratch.path("control"),
            sessionsDir: scratch.path("sessions"), sessionHome: home, plugins: nil, sharesPlugins: false))
        #expect(sharedMounts.map(\.host) == [scratch.path("control"), scratch.path("sessions"), base])
        // A per-session spec without a root is refused, never built smaller.
        #expect(SessionController.chatContainerMounts(
            projectMounts: .init(root: nil, base: nil), shared: false, controlBase: "", sessionsDir: "",
            sessionHome: home, plugins: nil, sharesPlugins: false) == nil)
    }

    /// The path mapping for a chat's working directory: through the root's mount (the only one holding it now), to the
    /// root's place inside the container, byte-equal to what the store and the transcript locator compute
    /// (`GitWorktreeManager.canonical`), and an agent's path below it maps back to the worktree's relative path.
    @Test func aChatsWorkingDirectoryMapsThroughTheRootMount() throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        let worktree = try scratch.directory("code/project/.nucleic/worktrees/s1")
        let home = try scratch.directory("sessions/s1/claude-home")
        let project = e4Project(root: root)
        let trust = scratch.snapshot([project])
        let checked = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        let mounts = try #require(SessionController.chatContainerMounts(
            projectMounts: checked, shared: false, controlBase: "", sessionsDir: "", sessionHome: home,
            plugins: nil, sharesPlugins: false))
        let workdir = SessionController.chatContainerWorkdir(worktree: worktree, mounts: mounts, trust: trust)
        #expect(workdir == GitWorktreeManager.canonical(worktree))
        #expect(HostPathBytes.isInside(workdir, root: mounts[0].container))
        #expect(AppStore.worktreeRelative(workdir + "/src/a.swift", worktree: worktree) == "src/a.swift")
        // The host's own spelling of the same file maps too (a hook that reports the source path).
        #expect(AppStore.worktreeRelative(e4RealPath(worktree) + "/src/a.swift", worktree: worktree) == "src/a.swift")
    }

    // MARK: - Item 5: one spelling, whole components, bytes

    /// Review C-12: the lock and edit tracking's mapping compares whole components by bytes. Fails before this round:
    /// the `Character` prefix took a sibling `s10` for `s1` (and gave "0/x"), missed `s1/\u{301}x`, and on macOS missed a
    /// path in `realpath`'s `/private` spelling of a worktree recorded under `/var`.
    @Test func theWorktreeMappingComparesWholeComponentsInOneSpelling() {
        #expect(AppStore.worktreeRelative("/w/s10/x", worktree: "/w/s1") == nil)
        #expect(AppStore.worktreeRelative("/w/s1/x", worktree: "/w/s1") == "x")
        #expect(AppStore.worktreeRelative("/w/s1/\u{301}x", worktree: "/w/s1") == "\u{301}x")
        #expect(AppStore.worktreeRelative("/w/s1/../s2/x", worktree: "/w/s1") == nil)
        #expect(AppStore.worktreeRelative("relative/x", worktree: "/w/s1") == nil)
        #if canImport(Darwin)
        #expect(AppStore.worktreeRelative("/private/var/e4/s1/x", worktree: "/var/e4/s1") == "x")
        #expect(AppStore.worktreeRelative("/var/e4/s1/x", worktree: "/private/var/e4/s1") == "x")
        #expect(AppStore.withoutPrivatePrefix("/private/variable") == nil)
        #endif
    }

    // MARK: - Item 2: the settings sheet decides against the live value

    /// Review C-3 and C-7, through the sheet's own builder (C-17). Fails before this round: the decision was taken
    /// against the copy the sheet opened on, so a value a peer stored meanwhile was replaced by nil; and SSH over
    /// cloudflared alone stored a value with the sandbox off.
    @Test func theSheetDecidesAgainstTheCurrentProject() {
        let opened = Project(name: "e4 sheet", rootPath: "/e4/sheet", defaultBranch: "main")
        let start = AppStore.ProjectSandboxSheetFields(project: opened)
        let unedited = start.sandbox(for: opened)
        #expect(AppStore.projectSandboxToStore(edited: unedited, opened: opened, current: opened) == nil)

        // A peer switched the sandbox on while the sheet was open: an untouched save keeps it.
        var current = opened
        current.sandbox = ProjectSandbox(enabled: true, image: "peer-image")
        #expect(AppStore.projectSandboxToStore(edited: unedited, opened: opened, current: current) == current.sandbox)
        // A field changed in the sheet replaces only that field of the current value.
        var longer = start
        longer.idleMinutes += 5
        let merged = AppStore.projectSandboxToStore(edited: longer.sandbox(for: opened), opened: opened, current: current)
        #expect(merged?.enabled == true)
        #expect(merged?.image == "peer-image")
        #expect(merged?.idleTimeoutSeconds == longer.idleMinutes * 60)
        // Switching it off in the sheet is a change of a field: stored as off, never removed.
        var off = AppStore.ProjectSandboxSheetFields(project: current)
        off.enabled = false
        #expect(AppStore.projectSandboxToStore(edited: off.sandbox(for: current), opened: current, current: current)?
            .enabled == false)

        // C-7: SSH over cloudflared alone, with the sandbox off, stores nothing; with the sandbox on it does.
        var ssh = start
        ssh.sshOverCloudflared = true
        #expect(AppStore.projectSandboxToStore(edited: ssh.sandbox(for: opened), opened: opened, current: opened) == nil)
        ssh.enabled = true
        #expect(AppStore.projectSandboxToStore(edited: ssh.sandbox(for: opened), opened: opened, current: opened)
            == ssh.sandbox(for: opened))
        // A project that has a value takes the field (it changes a stored value, it creates none).
        var sshOnStored = AppStore.ProjectSandboxSheetFields(project: current)
        sshOnStored.sshOverCloudflared = true
        #expect(AppStore.projectSandboxToStore(
            edited: sshOnStored.sandbox(for: current), opened: current, current: current)?.sshOverCloudflared == true)
    }

    /// C-7 in the peer sync: SSH over cloudflared alone, with the sandbox off, keeps a project with no value without one.
    /// Fails before this round (it stored a disabled value).
    @Test func thePeerSyncIgnoresSSHAloneWhileTheSandboxIsOff() {
        var project = Project(name: "e4 peer", rootPath: "/e4/peer", defaultBranch: "main")
        #expect(SharedProjectSettingsFields.apply(
            .bool(true), field: SharedProjectSettingsFields.sandboxSSHOverCloudflared, to: &project))
        #expect(project.sandbox == nil)
        #expect(SharedProjectSettingsFields.apply(
            .bool(true), field: SharedProjectSettingsFields.sandboxEnabled, to: &project))
        #expect(project.sandbox?.enabled == true)
        // With a value, the field is stored as before.
        #expect(SharedProjectSettingsFields.apply(
            .bool(true), field: SharedProjectSettingsFields.sandboxSSHOverCloudflared, to: &project))
        #expect(project.sandbox?.sshOverCloudflared == true)
    }

    /// The save path (C-3), the interleaving: the conditional marking stores a value in the row, then a stale save of a
    /// copy with none lands. The stored value survives, in the database and in the store. Fails before this round:
    /// `updateProject` saved the whole row with NULL.
    @Test func aStaleSaveNeverStoresNilOverAValue() async throws {
        let database = try GRDBMetadataStore(path: nil)
        let project = Project(name: "e4 row", rootPath: "/e4/row", defaultBranch: "main")
        try await database.saveProject(project)
        #expect(try await database.storeProjectSandboxIfUnset(id: project.id, sandbox: ProjectSandbox(allowHostExec: false)))
        var stale = project
        stale.name = "e4 renamed"
        let stored = try await database.saveProjectKeepingSandbox(stale)
        #expect(stored.sandbox == ProjectSandbox(allowHostExec: false))
        let row = try #require(try await database.loadProjects().first { $0.id == project.id })
        #expect(row.sandbox == ProjectSandbox(allowHostExec: false))
        #expect(row.name == "e4 renamed")
        // A given value is written as given.
        var changed = row
        changed.sandbox = ProjectSandbox(enabled: true)
        #expect(try await database.saveProjectKeepingSandbox(changed).sandbox == ProjectSandbox(enabled: true))

        // Through the store: its copy has no value, the row got one behind it, the stale save keeps the row's.
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try e4MakeStore(scratch)
            let plain = Project(name: "e4 store", rootPath: try scratch.directory("code/plain"), defaultBranch: "main")
            try await store.database.saveProject(plain)
            await store.loadProjects()
            #expect(try await store.database.storeProjectSandboxIfUnset(
                id: plain.id, sandbox: ProjectSandbox(allowHostExec: false)))
            var sheetCopy = try #require(store.project(plain.id))
            #expect(sheetCopy.sandbox == nil)
            sheetCopy.defaultBranch = "trunk"
            await store.updateProject(sheetCopy, publishShared: false)
            let saved = try #require(try await store.database.loadProjects().first { $0.id == plain.id })
            #expect(saved.sandbox == ProjectSandbox(allowHostExec: false))
            #expect(saved.defaultBranch.value == "trunk")
            #expect(store.project(plain.id)?.sandbox == ProjectSandbox(allowHostExec: false))
        }
    }

    // MARK: - Item 4: remembered roots

    /// C-6: when the remembered roots cannot be made durable (here `host-git` is a file, so nothing can be written
    /// there), deleting a sandboxed project is refused with an error the user sees, and nothing is removed. Fails before
    /// this round: the failure was logged and the row deleted.
    @Test func aDeletionIsRefusedWhenTheRootsCannotBeSaved() async throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        try Data("not a folder".utf8).write(to: dataRoot.appendingPathComponent("host-git"))
        let root = try scratch.directory("code/kept")
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try e4MakeStore(scratch)
            var project = Project(name: "e4 kept", rootPath: root, defaultBranch: "main")
            project.sandbox = ProjectSandbox(enabled: true)
            try await store.database.saveProject(project)
            await store.loadProjects()
            store.lastError = nil
            await store.deleteProject(project.id)
            #expect(store.lastError == AppStore.hostGitRememberRefusedText(projectName: "e4 kept", moving: false))
            #expect(try await store.database.loadProjects().contains { $0.id == project.id })
            #expect(store.project(project.id) != nil)
            // The snapshot holds the roots for the run anyway.
            #expect(HostGitTrust.current.isInsideAgentWritableRoot(e4RealPath(root)))
        }
    }

    /// C-10: leased lanes held in the node's own folder (`<node>/lanes/<id>/tree`) are remembered as the ONE folder that
    /// holds them, not one entry per lane. Fails before this round: two entries per lane (`<node>/lanes/<id>`, both
    /// spellings).
    @Test func leasedLanesInTheNodesFolderAreRememberedOnce() async throws {
        let scratch = try E4Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let first = try scratch.directory("node/lanes/a/tree")
        let second = try scratch.directory("node/lanes/b/tree")
        let lanes = scratch.path("node/lanes")
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try e4MakeStore(scratch)
            #expect(store.hostGitCheckedLeaseCheckout(URL(fileURLWithPath: first, isDirectory: true)) != nil)
            #expect(store.hostGitCheckedLeaseCheckout(URL(fileURLWithPath: second, isDirectory: true)) != nil)
            let remembered = store.hostGitRememberedRoots()
            #expect(remembered.contains { HostPathBytes.same($0, lanes) })
            #expect(!remembered.contains { HostPathBytes.isStrictlyInside($0, root: lanes) })
            let onDisk = AppStore.loadHostGitRememberedRoots(dataRoot: dataRoot)
            #expect(onDisk.filter { HostPathBytes.isInside($0, root: lanes) }.count == 1)
            #expect(HostGitTrust.current.isInsideAgentWritableRoot(e4RealPath(second)))
        }
    }

    /// The pruning the set applies when it grows: an entry inside another entry is dropped (by whole components).
    @Test func rememberedRootsInsideAnotherAreNotKept() {
        #expect(AppStore.prunedRememberedRoots(["/a/b", "/a", "/a/b/c", "/ab", "/a\u{301}"]) == ["/a", "/ab", "/a\u{301}"])
    }
}

// MARK: - Item 4(d): relocation

@MainActor
@Suite("H3 round 6e (E4): a moved project's old location stays remembered", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct AppStoreRoundSixERelocationTests {
    /// C-13: a project that contributes roots, moved, leaves its OLD location in the remembered set (a copy left behind
    /// is never exempt, after a relaunch too). Fails before this round: only the new location was ever remembered.
    @Test func aMovedSandboxedProjectsOldLocationIsRemembered() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("transcripts"))
        ) { _ in ScriptedBackend { _, _ in } }
        var project = try #require(await store.addProject(name: "e4 move", rootPath: repo.root, defaultBranch: "main"))
        project.sandbox = ProjectSandbox()
        await store.updateProject(project, publishShared: false)
        let stored = try #require(store.project(project.id))
        let oldRoot = try #require(HostPathBytes.lexical(stored.rootPath))
        let destParent = (repo.container as NSString).appendingPathComponent("relocated")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
        var waited = 0
        while store.moving && waited < 3000 {
            try? await Task.sleep(for: .milliseconds(10))
            waited += 10
        }
        #expect(store.lastError == nil)
        #expect(store.hostGitRememberedRoots().contains { HostPathBytes.same($0, oldRoot) })
        #expect(AppStore.loadHostGitRememberedRoots(dataRoot: NucleicPaths.dataRoot)
            .contains { HostPathBytes.same($0, oldRoot) })
    }
}

// MARK: - Helpers

/// A temporary folder in `realpath`'s spelling, removed by the test.
private struct E4Scratch {
    let base: String

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-e4-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        base = e4RealPath(made.path)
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

private func e4RealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func e4Project(root: String, worktreeBase: String? = nil) -> Project {
    var project = Project(name: "e4", rootPath: root, defaultBranch: "main", worktreeBase: worktreeBase)
    project.sandbox = ProjectSandbox(enabled: true)
    return project
}

/// A store over an in-memory database, with an idle backend and transcripts in the scratch folder.
@MainActor
private func e4MakeStore(_ scratch: E4Scratch) throws -> AppStore {
    AppStore(
        database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: scratch.path("transcripts"), isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
}
#endif
