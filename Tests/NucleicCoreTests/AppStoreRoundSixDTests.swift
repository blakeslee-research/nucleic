// H3 fix round 6d, W5a (.orchestra-notes/h3-6d-w5a.md): the call-site operands (item 1), the mount sources checked
// where the mount list is built (item 2), the remembered roots of deleted projects and of lane checkouts (items 3 and
// 4), the settings sheet and the peer sync no longer storing a sandbox value by accident and the conditional sandbox
// update (item 5), the wiring of the new notice kinds (item 6), the byte-exact mount comparisons (item 7).
// Temporary folders only (a fresh data root per test that writes one; the control base is the test process's own,
// `TestProcessGuards`); nothing starts a container or a VM. POSIX only: links and `realpath`.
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
@Suite("H3 round 6d (W5a): operands, mount sources, remembered roots, sandbox values", .serialized,
    .isolatedContainerSettings)
struct AppStoreRoundSixDTests {
    // MARK: - Item 1: operands

    /// The operand check is by bytes: an empty value and a first byte `-` (also before a combining mark, which a
    /// `Character` test would read as another first letter) are refused before git; a minus sign (U+2212) is not a dash.
    @Test func operandRefusesEmptyAndDashByBytes() throws {
        for refused in ["", "-x", "--force", "-\u{301}x"] {
            #expect(throws: GitError.self) { _ = try AppStore.hostGitOperand(refused) }
        }
        for accepted in ["main", "feature/x", "\u{2212}x", "caf\u{E9}"] {
            #expect(try AppStore.hostGitOperand(accepted) == accepted)
        }
    }

    /// Delta review 8 F7, `deleteLocalBranch`: a branch name that reads as an option is refused before any git runs.
    /// Fails before this round: `git branch -d --force` ran and its own error came back (no "can't be passed").
    @Test func branchDeleteRefusesAnOptionLikeNameBeforeGit() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("repo")
        try await w5MakeRepository(at: root)
        let store = try w5MakeStore(scratch)
        let project = Project(name: "w5 branch", rootPath: root, defaultBranch: "main")
        let outcome = await store.deleteLocalBranch("--force", in: project)
        guard case .failed(let message) = outcome else {
            Issue.record("expected a refusal, got \(outcome)")
            return
        }
        #expect(message.contains("can't be passed to git"))
        // An ordinary branch still deletes (the marker before it is accepted by git).
        try await NucleicCore.GitRunner().checked(["branch", "w5-side"], in: root)
        #expect(await store.deleteLocalBranch("w5-side", in: project) == .deleted)
    }

    // MARK: - Item 2: mount sources checked where the mount list is built

    /// Delta review 9 F1, the review's sequence: the project's default worktree base is replaced by a link to another
    /// folder of the user's. The old `containerSpec` mounted `canonical(base)`, which is that other folder (asserted
    /// first); now the check refuses, so the turn is refused and nothing is mounted.
    @Test func worktreeBaseReplacedByALinkIsRefused() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        let other = try scratch.directory("code/users-own-project")
        try scratch.directory("code/project/.nucleic")
        try FileManager.default.createSymbolicLink(atPath: root + "/.nucleic/worktrees", withDestinationPath: other)
        let project = w5Project(root: root)
        // What the old code mounted read-write: the link's target.
        #expect(w5RealPath(GitWorktreeManager.canonical(project.resolvedWorktreeBase)) == w5RealPath(other))

        let trust = scratch.snapshot([project])
        #expect(SessionController.checkedProjectMounts(project, shared: false, trust: trust) == nil)
        // Also for the shared Control layout's custom-base mount, and with no snapshot root for the project at all
        // (the walk below the anchor is `lstat` on each component, whatever the snapshot holds).
        #expect(SessionController.checkedProjectMounts(project, shared: true, trust: trust) == nil)
        #expect(SessionController.checkedProjectMounts(project, shared: false, trust: scratch.snapshot([])) == nil)
        // And so, the M29 text the turn ends with names no path.
        let text = HostGitRefusal.linkedFolder(.chatStart).description
        #expect(text.hasPrefix("Nucleic didn't start this chat"))
        #expect(!text.contains(scratch.base))
    }

    /// A link the user made ABOVE the project root (another volume linked into the home folder) is the user's own: both
    /// sources are accepted, spelled as checked (through the link, i.e. the link's target), and the working directory
    /// spelled inside the root mount exists there.
    @Test func usersLinkAboveTheRootStillWorks() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let real = try scratch.directory("volume/project")
        try scratch.directory("volume/project/.nucleic/worktrees/s1")
        try FileManager.default.createSymbolicLink(atPath: scratch.path("home"), withDestinationPath: scratch.path("volume"))
        let project = w5Project(root: scratch.path("home/project"))
        let trust = scratch.snapshot([project])

        let mounts = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        #expect(mounts.root == w5RealPath(real))
        // Round 6e (review C-1): the base inside the root is checked but no longer a mount of its own.
        #expect(mounts.base == nil)
        #expect(mounts.checkedBase == w5RealPath(real) + "/.nucleic/worktrees")
        let workdir = ScratchContainerMounts.path(
            project.resolvedWorktreeBase + "/s1", spelledInside: try #require(mounts.root), trust: trust)
        #expect(workdir == w5RealPath(real) + "/.nucleic/worktrees/s1")
    }

    /// A worktree base configured outside the project is its own anchor: accepted, spelled as checked.
    @Test func worktreeBaseOutsideTheProjectStillWorks() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/project")
        let trees = try scratch.directory("trees")
        let project = w5Project(root: root, worktreeBase: trees)
        let trust = scratch.snapshot([project])
        let mounts = try #require(SessionController.checkedProjectMounts(project, shared: false, trust: trust))
        #expect(mounts.root == w5RealPath(root))
        #expect(mounts.base.map { HostPathBytes.isInside($0, root: w5RealPath(trees)) } == true)
    }

    /// A base that does not exist yet (before the first chat) is kept as recorded below the checked root; a regular file
    /// on the way, or a recorded folder that is not below its anchor (a prefix without a separator), is refused.
    @Test func missingBaseIsKeptAndOtherShapesAreRefused() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("p")
        let trust = scratch.snapshot([])
        #expect(ScratchContainerMounts.checkedMountSource(root + "/.nucleic/worktrees", anchor: root, trust: trust)
            == w5RealPath(root) + "/.nucleic/worktrees")
        try "x".write(toFile: root + "/.nucleic-file", atomically: true, encoding: .utf8)
        #expect(ScratchContainerMounts.checkedMountSource(root + "/.nucleic-file/w", anchor: root, trust: trust) == nil)
        try scratch.directory("px")
        #expect(ScratchContainerMounts.checkedMountSource(scratch.path("px"), anchor: root, trust: trust) == nil)
    }

    // MARK: - Item 7: bytes in the mount selection

    /// `covers` compares whole components by bytes: a folder whose name starts with a combining mark lies below its
    /// parent (the old `hasPrefix(root + "/")` read `/\u{301}` as one character and said no: fails before this round),
    /// and a sibling sharing a prefix without a separator is never covered.
    @Test func coversComparesWholeComponentsByBytes() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let host = try scratch.directory("a")
        try scratch.directory("a/\u{301}b")
        try scratch.directory("ab")
        let trust = scratch.snapshot([])
        #expect(ScratchContainerMounts.covers(host, host + "/\u{301}b", trust: trust))
        #expect(!ScratchContainerMounts.covers(host, scratch.path("ab"), trust: trust))
        #expect(ScratchContainerMounts.path(host + "/\u{301}b", spelledInside: host, trust: trust)
            .map { HostPathBytes.same($0, host + "/\u{301}b") } == true)
    }

    // MARK: - Item 3: a deleted project's roots are remembered

    /// Delta review 9 F2: delete a sandboxed project, "relaunch" (a new store on the same data root), add the same folder
    /// again without a sandbox: its roots are loaded from the data root and the re-added folder is a root, its repository
    /// not exempt. Fails before this round: nothing was persisted (the loaded set is empty, and the snapshot built from
    /// it exempts the re-added repository).
    @Test func deletedProjectsRootsSurviveARelaunch() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let root = try scratch.directory("code/removed")
        try await w5MakeRepository(at: root)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            // Round 6e (review C-16): what the second store's own first publication holds must come from the file alone,
            // never from the first store's memory. Restated (integration report, E22; class F, the fixture's way of
            // isolating the two stores): the app's store is never released in this suite (probe d11: still alive 15 s
            // after its scope), so instead of waiting for it to go, its own slot of the process's snapshot is set back to
            // the base roots (`publish`, by the first store as owner), before the second store and again at the end.
            let first = try w5MakeStore(scratch)
            var project = Project(name: "w5 removed", rootPath: root, defaultBranch: "main")
            project.sandbox = ProjectSandbox(enabled: true)
            try await first.database.saveProject(project)
            await first.loadProjects()
            await first.deleteProject(project.id)
            #expect(AppStore.loadHostGitRememberedRoots(dataRoot: dataRoot).contains { HostPathBytes.same($0, root) })
            HostGitTrust.publish(w5BaseSnapshot(), by: first)
            let commonDirectory = w5RealPath(root) + "/.git"
            #expect(!HostGitTrust.current.isInsideAgentWritableRoot(w5RealPath(root)))

            // "Relaunch": a second store on the same data root, and the same folder (and one inside it) added again
            // without a sandbox. Its first publication (the `projects` didSet in `loadProjects`) holds the remembered
            // roots: the re-added folder is agent-writable and its repository is not exempt.
            let second = try w5MakeStore(scratch)
            let readded = Project(name: "w5 again", rootPath: root, defaultBranch: "main")
            let inside = Project(
                name: "w5 inside", rootPath: try scratch.directory("code/removed/vendor"), defaultBranch: "main")
            try await second.database.saveProject(readded)
            try await second.database.saveProject(inside)
            await second.loadProjects()
            let published = HostGitTrust.current
            #expect(published.isInsideAgentWritableRoot(w5RealPath(root)))
            #expect(!published.keepsRepositoryPrograms(commonDirectory: commonDirectory))
            // The control: the same projects without the remembered roots make the folder's repository exempt.
            let start = HostGitTrustSnapshot.initial(
                controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
            #expect(start.merging(projects: [readded]).keepsRepositoryPrograms(commonDirectory: commonDirectory))
            // The first store's slot set back to the base once more (had any of its own tasks published since): the root
            // is still held, so it is the second store's.
            HostGitTrust.publish(w5BaseSnapshot(), by: first)
            let secondOnly = HostGitTrust.current
            #expect(secondOnly.isInsideAgentWritableRoot(w5RealPath(root)))
            #expect(!secondOnly.keepsRepositoryPrograms(commonDirectory: commonDirectory))
            withExtendedLifetime(first) {}
            withExtendedLifetime(second) {}
        }
    }

    // MARK: - Item 4: leased and followed lanes

    /// Delta review 9 F3, followed lanes: the lanes base of a never-sandboxed local project is checked link-free and
    /// remembered (snapshot and file) before the node is told the lane's path; a lanes base replaced by a link is refused
    /// and not remembered.
    @Test func laneBaseIsRememberedOrRefused() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let root = try scratch.directory("code/host-only")
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try w5MakeStore(scratch)
            let project = Project(name: "w5 lanes", rootPath: root, defaultBranch: "main")
            let lane = project.resolvedWorktreeBase + "/.lanes/s1"
            #expect(store.hostGitAcceptLaneBase(containing: lane, of: project))
            let lanesBase = project.resolvedWorktreeBase + "/.lanes"
            #expect(store.hostGitRememberedRoots().contains { HostPathBytes.same($0, lanesBase) })
            #expect(AppStore.loadHostGitRememberedRoots(dataRoot: dataRoot).contains { HostPathBytes.same($0, lanesBase) })
            #expect(HostGitTrust.current.isInsideAgentWritableRoot(w5RealPath(root) + "/.nucleic/worktrees/.lanes/s1"))

            // Another project whose lanes base is a link below its root: refused, nothing remembered for it.
            let linkedRoot = try scratch.directory("code/linked")
            let elsewhere = try scratch.directory("elsewhere")
            try scratch.directory("code/linked/.nucleic/worktrees")
            try FileManager.default.createSymbolicLink(
                atPath: linkedRoot + "/.nucleic/worktrees/.lanes", withDestinationPath: elsewhere)
            let linked = Project(name: "w5 linked", rootPath: linkedRoot, defaultBranch: "main")
            #expect(!store.hostGitAcceptLaneBase(containing: linked.resolvedWorktreeBase + "/.lanes/s1", of: linked))
            #expect(!store.hostGitRememberedRoots().contains { $0.contains("code/linked") })
        }
    }

    /// Delta review 9 F3, the lease grantor: the checkout handed to the lease server is checked from its project's
    /// anchor, its containing folder remembered, and the URL names exactly the checked path; a checkout replaced by a
    /// link is not handed over (nil: the server mounts nothing).
    @Test func leaseCheckoutIsCheckedAndRemembered() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let root = try scratch.directory("code/lent")
        try await w5MakeRepository(at: root)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try w5MakeStore(scratch)
            let project = Project(name: "w5 lent", rootPath: root, defaultBranch: "main")
            try await store.database.saveProject(project)
            await store.loadProjects()
            let tree = try scratch.directory("code/lent/.nucleic/worktrees/.lanes/s1")
            let url = try #require(store.hostGitCheckedLeaseCheckout(URL(fileURLWithPath: tree, isDirectory: true)))
            #expect(HostPathBytes.same(url.path, w5RealPath(tree)))
            #expect(store.hostGitRememberedRoots().contains {
                HostPathBytes.same($0, project.resolvedWorktreeBase + "/.lanes")
            })

            let outside = try scratch.directory("outside")
            try FileManager.default.createSymbolicLink(
                atPath: root + "/.nucleic/worktrees/.lanes/s2", withDestinationPath: outside)
            #expect(store.hostGitCheckedLeaseCheckout(
                URL(fileURLWithPath: root + "/.nucleic/worktrees/.lanes/s2", isDirectory: true)) == nil)
        }
    }

    // MARK: - Item 5: no sandbox value by accident

    /// Honest-use H1-5 / delta review 9 F4: the settings sheet stores a sandbox value for a project that has none only
    /// when a sandbox field was changed. Fails before this round: Save stored `ProjectSandbox(...)` on every save.
    @Test func sheetStoresASandboxOnlyWhenASandboxFieldChanged() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let bare = w5Project(root: try scratch.directory("bare"), sandbox: nil)
        // Round 6e (review C-17): through the sheet's own builder, decided against the current project (C-3).
        let fields = AppStore.ProjectSandboxSheetFields(project: bare)
        let unedited = fields.sandbox(for: bare)
        #expect(AppStore.projectSandboxToStore(edited: unedited, opened: bare, current: bare) == nil)
        var switchedOn = fields
        switchedOn.enabled = true
        #expect(AppStore.projectSandboxToStore(edited: switchedOn.sandbox(for: bare), opened: bare, current: bare)
            == switchedOn.sandbox(for: bare))
        var longer = fields
        longer.idleMinutes += 1
        #expect(AppStore.projectSandboxToStore(edited: longer.sandbox(for: bare), opened: bare, current: bare)
            == longer.sandbox(for: bare))
        // Round 6e: a project that already has a value keeps it exactly when nothing was changed in the sheet (before:
        // the edited value, rebuilt from the sheet's fields, was stored even unchanged).
        let stored = w5Project(root: bare.rootPath, sandbox: ProjectSandbox())
        let storedUnedited = AppStore.ProjectSandboxSheetFields(project: stored).sandbox(for: stored)
        #expect(AppStore.projectSandboxToStore(edited: storedUnedited, opened: stored, current: stored)
            == ProjectSandbox())
    }

    /// The peer sync: a field that leaves a project with no value as no value reads keeps nil; one that switches the
    /// sandbox on stores it. Fails before this round (any sandbox field created a value).
    @Test func peerSyncStoresASandboxOnlyWhenItCarriesOne() throws {
        var project = Project(name: "w5 peer", rootPath: "/w5/peer", defaultBranch: "main")
        #expect(SharedProjectSettingsFields.apply(
            .bool(false), field: SharedProjectSettingsFields.sandboxEnabled, to: &project))
        #expect(SharedProjectSettingsFields.apply(
            .bool(false), field: SharedProjectSettingsFields.sandboxSSHOverCloudflared, to: &project))
        #expect(SharedProjectSettingsFields.apply(.null, field: SharedProjectSettingsFields.sandboxImage, to: &project))
        #expect(project.sandbox == nil)
        #expect(SharedProjectSettingsFields.apply(
            .bool(true), field: SharedProjectSettingsFields.sandboxEnabled, to: &project))
        #expect(project.sandbox?.enabled == true)
        #expect(project.sandbox?.allowHostExec == false)
    }

    /// Delta review 9 F5, two interleaved writers: a settings save of a nested project lands after the store read its
    /// projects and before `deleteProject` marks them; the mark is a conditional update of the empty sandbox column, so
    /// the user's value is kept. Fails before this round: the stale copy was saved whole over it.
    @Test func markingNeverOverwritesAConcurrentSettingsSave() async throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"), isDirectory: true)
        let outerRoot = try scratch.directory("code/outer")
        let nestedRoot = try scratch.directory("code/outer/nested")
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = try w5MakeStore(scratch)
            var outer = Project(name: "w5 outer", rootPath: outerRoot, defaultBranch: "main")
            outer.sandbox = ProjectSandbox(enabled: true)
            let nested = Project(name: "w5 nested", rootPath: nestedRoot, defaultBranch: "main")
            try await store.database.saveProject(outer)
            try await store.database.saveProject(nested)
            await store.loadProjects()
            // The other writer: a settings save the store's copy has not seen.
            var saved = nested
            saved.sandbox = ProjectSandbox(enabled: false, image: "w5-user-image")
            try await store.database.saveProject(saved)

            await store.deleteProject(outer.id)

            let row = try #require(try await store.database.loadProjects().first { $0.id == nested.id })
            #expect(row.sandbox?.image == "w5-user-image")
        }
    }

    /// The conditional update itself: true and stored when the column is empty, false and untouched otherwise.
    @Test func conditionalSandboxUpdateTouchesOnlyAnEmptyColumn() async throws {
        let database = try GRDBMetadataStore(path: nil)
        let project = Project(name: "w5 row", rootPath: "/w5/row", defaultBranch: "main")
        try await database.saveProject(project)
        #expect(try await database.storeProjectSandboxIfUnset(id: project.id, sandbox: ProjectSandbox()))
        #expect(try await database.loadProjects().first?.sandbox == ProjectSandbox())
        #expect(!(try await database.storeProjectSandboxIfUnset(
            id: project.id, sandbox: ProjectSandbox(enabled: true, image: "other"))))
        #expect(try await database.loadProjects().first?.sandbox == ProjectSandbox())
    }

    // MARK: - Item 6: the new cases reach the user

    /// The wiring line: a new kind gets its own text, a repair notice never replaces a banner already showing, and a
    /// replaced set-up folder reads as its own refusal. Fails before this round (the general sentence; the banner
    /// replaced; nil).
    @Test func newKindsReachTheUser() throws {
        let scratch = try W5Scratch()
        defer { scratch.remove() }
        let store = try w5MakeStore(scratch)
        let linked = HostGitNotice(
            kind: .linkedFolder, commonDirectory: "/w5/p/.git", workTree: nil, redactedKeys: [], verb: "start",
            detail: HostGitLinkedFolderStep.chatStart.rawValue)
        #expect(AppStore.hostGitNoticeText(linked, projectName: "Demo", isNucleicControlled: false)
            .hasPrefix("Nucleic didn't start this chat"))
        store.lastError = "an earlier banner"
        store.presentHostGitNotice(HostGitNotice(
            kind: .indexRecovered, commonDirectory: "/w5/p/.git", workTree: nil, redactedKeys: [], verb: "commit",
            detail: "completed"))
        #expect(store.lastError == "an earlier banner")
        let replaced = HostGitRefusal.setupDestinationReplaced(.clone, repositoryHash: nil)
        #expect(AppStore.hostGitSetupRefusalText(replaced, verb: "clone") == replaced.description)
    }
}

// MARK: - Helpers

/// A temporary folder in `realpath`'s spelling, removed by the test.
private struct W5Scratch {
    let base: String

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-w5-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        base = w5RealPath(made.path)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = relative.hasPrefix("/") ? relative : path(relative)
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

private func w5Project(root: String, worktreeBase: String? = nil, sandbox: ProjectSandbox? = ProjectSandbox(enabled: true))
    -> Project
{
    var project = Project(name: "w5", rootPath: root, defaultBranch: "main", worktreeBase: worktreeBase)
    project.sandbox = sandbox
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

/// The base roots only: what the trust snapshot holds for an owner that has published nothing (the same values as the
/// holder's own base, `HostGitTrustOwners.baseSnapshot()`, which is private to the product).
private func w5BaseSnapshot() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot.initial(
        controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
}

/// A repository at `path` on `main` with one commit, made through the app's runner (outside every root).
private func w5MakeRepository(at path: String) async throws {
    let git = NucleicCore.GitRunner()
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await git.checked(["init", "-b", "main"], in: path)
    try await git.checked(["config", "user.name", "Nucleic Test"], in: path)
    try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: path)
    try await git.checked(["config", "commit.gpgsign", "false"], in: path)
    try "# w5\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
    try await git.checked(["add", "-A"], in: path)
    try await git.checked(["commit", "-m", "initial"], in: path)
}
#endif
