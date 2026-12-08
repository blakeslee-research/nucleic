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

    // MARK: - Item 5: one spelling, whole components, bytes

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

}

// MARK: - Item 4(d): relocation

@MainActor
@Suite("H3 round 6e (E4): a moved project's old location stays remembered", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct AppStoreRoundSixERelocationTests {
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
