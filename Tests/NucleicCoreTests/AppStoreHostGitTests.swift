// Part J of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.2, 3.7, 3.10, 3.12.4, 3.12.7 and 5.3 J):
// the store's trust publication, the pending scopes of the flows that make a repository before it is recorded, the
// launch recovery, the SDK's profile root, the notices, and the review's additions (the removal of a project, the
// standby prewarm, the carried changes, every notice's text). Real git in throwaway repositories under the temporary
// directory or below the test process's own control base (`TestProcessGuards`), never the user's home, data root or
// control base. Each test names, in its comment, the line it fails without. Tests that need the container service
// (Nucleic Control, the standby guard) run only where it exists. The file uses links and `realpath`: POSIX only.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

@MainActor
@Suite(
    "AppStore host git (part J): trust, pending scopes, launch recovery, notices", .serialized,
    .isolatedContainerSettings)
struct AppStoreHostGitTests {
    // MARK: - The trust snapshot (3.2; review addition A)

    /// Fails without `publishHostGitTrust()` in the `projects` `didSet` (`AppStore.swift`, the property `projects`).
    @Test func trustPublishedOnProjectChange() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let root = scratch.path("j-trust-\(scratch.tag)")
        try await jMakeRepository(at: root)
        let common = root + "/.git"
        #expect(!HostGitTrust.current.recordedCommonDirectories.contains(common))
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        var project = try #require(await store.addProject(name: "J trust", rootPath: root, defaultBranch: "main"))
        // The load that registered the project published it, synchronously with the change of the list.
        #expect(HostGitTrust.current.recordedCommonDirectories.contains(common))
        // A sandbox switched on: the root is an agent-writable root, and the repository is not exempt, at once.
        project.sandbox = ProjectSandbox(enabled: true)
        await store.updateProject(project, publishShared: false)
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(root))
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(root + "/.nucleic/worktrees"))
        #expect(!HostGitTrust.current.exemptCommonDirectories.contains(common))
        withExtendedLifetime(store) {}
    }

    // MARK: - Pending scopes (3.2, 3.7)

    /// Fails without the pending scope around `initRepo` in `createProject(name:parentDir:nucleicControl:initGitRepo:)`:
    /// the seed commit's calls into the unrecorded folder in the control base are refused ("Couldn't initialize a git
    /// repo").
    @Test func newControlProjectInitSucceeds() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        // A new folder in the control base, an agent-writable root, recorded only once the project is saved.
        let created = await store.createProject(
            name: "j-init-\(scratch.tag)", parentDir: ProjectCloner.controlBase, nucleicControl: false,
            initGitRepo: true)
        defer { if let created { try? FileManager.default.removeItem(atPath: created.rootPath) } }
        #expect(store.lastError == nil)
        let project = try #require(created)
        #expect(project.isNucleicControlled)
        #expect(try await NucleicCore.GitRunner().checked(["log", "--format=%s"], in: project.rootPath)
            == "Initial commit")
        #if !os(Linux)
        // The Nucleic Control path itself, where the container service exists.
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let control = await store.createProject(
            name: "j-control-\(scratch.tag)", parentDir: nil, nucleicControl: true, initGitRepo: false)
        defer { if let control { try? FileManager.default.removeItem(atPath: control.rootPath) } }
        #expect(store.lastError == nil)
        let controlProject = try #require(control)
        #expect(controlProject.isNucleicControlled)
        #expect(try await NucleicCore.GitRunner().checked(["log", "--format=%s"], in: controlProject.rootPath)
            == "Initial commit")
        #endif
    }

    #if !os(Linux)
    /// Section 3.7: fails without the `checkWorkTree(source)` check at the start of `runCloneIntoControl` (the clone of
    /// a folder whose `.git` is a pointer then fails with git's own error, not M8's text).
    @Test func convertRefusedForPointerAtRoot() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        // A sandboxed project whose folder holds a `.git` pointer: a linked worktree or a submodule checkout.
        let folder = "j-pointer-\(scratch.tag)"
        let root = scratch.path(folder)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "gitdir: \(scratch.path("elsewhere"))/.git/worktrees/x\n"
            .write(toFile: root + "/.git", atomically: true, encoding: .utf8)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        var project = try #require(await store.addProject(name: "J pointer", rootPath: root, defaultBranch: "main"))
        project.sandbox = ProjectSandbox(enabled: false)
        await store.updateProject(project, publishShared: false)
        let control = await store.cloneProjectIntoControl(project.id)
        defer { if let control { try? FileManager.default.removeItem(atPath: control.rootPath) } }
        #expect(control == nil)
        let m8 = HostGitRefusal.location(.unsupportedLayout, repositoryHash: nil).description
        #expect(store.lastError?.contains(m8) == true)
        #expect(!FileManager.default.fileExists(atPath: ProjectCloner.controlBase + "/" + folder))
    }

    #endif

    /// Step 0: fails without the one pending scope around `repairGit` and `verify` in `runMove` (the repair's location
    /// of the new root in the control base is refused: "Move failed; the original was left untouched").
    @Test func safeMoveIntoControlBaseRepairsAndVerifies() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let folder = "j-move-\(scratch.tag)"
        let root = scratch.path(folder)
        try await jMakeRepository(at: root)
        // A linked worktree made by hand inside the tree. Round 6f (RB-5, H3-D137; integration 6a, class T): no chat
        // records it, so the move no longer repairs it (below); the repair and the verify enter the CHAT's worktree.
        try await NucleicCore.GitRunner().checked(
            ["worktree", "add", "-b", "j-move-wt", root + "/.nucleic/worktrees/j-move-wt"], in: root)
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { jNow }),
            transcriptsDir: URL(fileURLWithPath: scratch.path("transcripts"), isDirectory: true), now: { jNow }
        ) { _ in
            ScriptedBackend { e, _ in
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = try #require(await store.addProject(name: "J move", rootPath: root, defaultBranch: "main"))
        defer { try? FileManager.default.removeItem(atPath: ProjectCloner.controlBase + "/" + folder) }
        let sessionID = try await store.createSession(in: project, title: "j move", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        _ = try #require(await store.sessions(for: project.id).first?.worktreePath)
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
        #expect(store.lastError == nil)
        let moved = try #require(store.project(project.id))
        #expect(moved.isNucleicControlled)
        #expect(try await NucleicCore.GitRunner().checked(["rev-parse", "--show-toplevel"], in: moved.rootPath) != "")
        let recorded = try #require(await store.sessions(for: project.id).first?.worktreePath)
        #expect(recorded.hasPrefix(moved.rootPath + "/"))
        let status = try await NucleicCore.GitRunner().run(["status", "--porcelain"], in: recorded)
        #expect(status.ok)
        // The hand-made worktree kept its old link (to the removed original): the app's runner refuses it.
        await #expect(throws: HostGitRefusal.self) {
            _ = try await NucleicCore.GitRunner().run(
                ["status", "--porcelain"], in: moved.rootPath + "/.nucleic/worktrees/j-move-wt")
        }
    }

    // MARK: - The launch recovery (3.12.4) and the SDK's root (3.12.7)

    /// Fails without the launch call in `recoverInterruptedGitOperations()` (`AppStore+GitRecovery.swift`): the journal
    /// entry stays, `<C>/config` lacks the upstream, and the worktree's `.git` keeps naming the app-owned directory.
    @Test func launchRecoveryCompletesPendingReplayAndFixesUp() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: scratch.path("data"), isDirectory: true)
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let root = scratch.path("j-launch-\(scratch.tag)")
            try await jMakeRepository(at: root)
            let common = root + "/.git"
            let worktree = scratch.path("j-launch-wt")
            try await NucleicCore.GitRunner().checked(["worktree", "add", "-b", "j-launch", worktree], in: root)
            let profile = HostGitProfile.profileDirectory(
                commonDirectory: common, adminDirectoryName: nil, dataRoot: dataRoot)
            // A crash between `worktree add` and its fix-up: the new worktree's pointer names the app-owned directory.
            try "gitdir: \(profile)/worktrees/j-launch-wt\n".write(
                toFile: worktree + "/.git", atomically: true, encoding: .utf8)
            // A crash between `push -u` and its replay: the upstream is in the app-owned `config` only, journaled.
            try FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true)
            try "[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n".write(
                toFile: profile + "/config", atomically: true, encoding: .utf8)
            try HostGitReplayJournal.record(
                [], verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: common,
                profileDirectory: profile, dataRoot: dataRoot)

            let store = jMakeStore(transcripts: scratch.path("transcripts"))
            let project = Project(name: "J launch", rootPath: root, defaultBranch: "main", createdAt: jNow)
            try await store.database.saveProject(project)
            try await store.database.saveSession(Session(
                id: SessionID(rawValue: "j-launch-\(scratch.tag)"), projectID: project.id, backend: .claudeCode,
                title: "J launch", worktreePath: worktree, branch: "j-launch",
                transcriptPath: scratch.path("j-launch.jsonl"), createdAt: jNow, updatedAt: jNow))

            await store.recoverInterruptedGitOperations()

            #expect(try String(contentsOfFile: worktree + "/.git", encoding: .utf8)
                == "gitdir: \(common)/worktrees/j-launch-wt\n")
            #expect(try await NucleicCore.GitRunner().checked(
                ["config", "--file", common + "/config", "--get", "branch.main.remote"], in: root) == "origin")
            #expect(HostGitReplayJournal.pending(commonDirectory: common, dataRoot: dataRoot) == nil)
        }
    }

    // MARK: - The removal of a project (review addition B)

    /// Fails without the marking of nested projects in `deleteProject(_:)` (`AppStore.swift`): the nested project keeps
    /// no sandbox value, and the records alone make it exempt once the outer project is gone.
    @Test func removingAProjectKeepsNestedProjectsNonExempt() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let outer = scratch.path("j-outer-\(scratch.tag)")
        let nested = outer + "/nested"
        let apart = scratch.path("j-apart-\(scratch.tag)")
        try await jMakeRepository(at: outer)
        try await jMakeRepository(at: nested)
        try await jMakeRepository(at: apart)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        var outerProject = try #require(await store.addProject(name: "J outer", rootPath: outer, defaultBranch: "main"))
        outerProject.sandbox = ProjectSandbox(enabled: true)
        await store.updateProject(outerProject, publishShared: false)
        let nestedProject = try #require(await store.addProject(name: "J nested", rootPath: nested, defaultBranch: "main"))
        let apartProject = try #require(await store.addProject(name: "J apart", rootPath: apart, defaultBranch: "main"))
        #expect(store.project(nestedProject.id)?.sandbox == nil)

        await store.deleteProject(outerProject.id)

        // The nested project carries the disabled sandbox the shared-settings sync stores: off, as it reads in Settings.
        let marked = try #require(store.project(nestedProject.id))
        #expect(marked.sandbox == ProjectSandbox(allowHostExec: false))
        #expect(marked.sandbox?.enabled == false)
        #expect(marked.effectiveSandbox == nil)
        #expect(store.project(apartProject.id)?.sandbox == nil)
        // Persisted: the snapshot a later launch builds from the records alone keeps it non-exempt.
        let records = try await store.database.loadProjects()
        #expect(records.first { $0.id == nestedProject.id }?.sandbox == ProjectSandbox(allowHostExec: false))
        let relaunch = HostGitTrustSnapshot.make(
            projects: records, controlBase: ProjectCloner.controlBase,
            sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        #expect(relaunch.recordedCommonDirectories.contains(nested + "/.git"))
        #expect(!relaunch.exemptCommonDirectories.contains(nested + "/.git"))
        #expect(relaunch.exemptCommonDirectories.contains(apart + "/.git"))
    }

    // MARK: - The standby prewarm (review addition C)

    #if !os(Linux)
    #endif

    // MARK: - The carried changes (review addition D)

    /// The first review's crafted index: an entry naming `../secret/id_key`, a file outside the chat's work tree. Fails
    /// without the checked copy in `restartInCorrectProject` (`AppStore.swift`): `diff HEAD --binary` on the real index
    /// prints the outside file, `git apply` refuses the `..` path, and the patch with the file's content is left in the
    /// next chat's worktree.
    @Test func carriedChangesNeverReadAFileOutsideTheWorkTree() async throws {
        let alpha = try await GitTestRepo()
        defer { alpha.cleanup() }
        let beta = try await GitTestRepo()
        defer { beta.cleanup() }
        let store = jMakeStore(transcripts: alpha.container + "/transcripts")
        let alphaProject = try #require(
            await store.addProject(name: "Alpha", rootPath: alpha.root, defaultBranch: "main"))
        let betaProject = try #require(
            await store.addProject(name: "Beta", rootPath: beta.root, defaultBranch: "main"))
        let id = try await store.createSession(in: alphaProject, title: "misrouted", prompt: "")
        let source = try #require(await store.sessions(for: alphaProject.id).first { $0.id == id }?.worktreePath)

        let marker = "OUTSIDE-MARKER-J"
        let secret = ((source as NSString).deletingLastPathComponent as NSString).appendingPathComponent("secret")
        try FileManager.default.createDirectory(atPath: secret, withIntermediateDirectories: true)
        try "\(marker)\n".write(toFile: secret + "/id_key", atomically: true, encoding: .utf8)
        // A placeholder of the same length, sorted where `../secret/id_key` sorts, renamed in the index, trailer fixed.
        let placeholder = ".aaaaaaaaaaaaaaa"
        try "placeholder\n".write(toFile: source + "/" + placeholder, atomically: true, encoding: .utf8)
        let git = NucleicCore.GitRunner()
        try await git.checked(["add", "--", placeholder], in: source)
        let indexPath = try await git.checked(
            ["rev-parse", "--path-format=absolute", "--git-path", "index"], in: source)
        var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: indexPath)))
        let needle = Array(placeholder.utf8)
        let start = try #require((0...(bytes.count - needle.count)).first {
            bytes[$0..<($0 + needle.count)].elementsEqual(needle)
        })
        bytes.replaceSubrange(start..<(start + needle.count), with: Array("../secret/id_key".utf8))
        let body = Array(bytes.dropLast(20))
        bytes = body + Array(Insecure.SHA1.hash(data: body))
        try Data(bytes).write(to: URL(fileURLWithPath: indexPath))

        let gate = Task { await store.projectMisrouteTarget(sessionID: id, paths: [beta.root + "/README.md"]) }
        #expect(await jEventually { store.projectMisrouteAlert(for: id) != nil })
        let alert = try #require(store.projectMisrouteAlert(for: id))
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await store.restartInCorrectProject(alert, carryChanges: true)
        }
        _ = await gate.value

        // The checked copy refused the entry: no patch was made, and nothing of the outside file reached the next chat.
        #expect(capture.notices.contains { $0.kind == .indexRefused })
        let next = try #require(await store.sessions(for: betaProject.id).first)
        let worktree = try #require(next.worktreePath)
        #expect(!FileManager.default.fileExists(atPath: worktree + "/" + AppStore.carriedPatchName))
        #expect(!jTreeContains(worktree, marker))
        #expect(!(store.lastError ?? "").contains(marker))
    }

    // MARK: - Notices (3.10; review addition E)

    /// Section 3.10 (H3-D18). Fails without the redaction and the cap in `keyList`.
    @Test func keysRedactedAndCapped() {
        let keys = [
            "credential.https://user@h.example/r.helper", "url.git@h.example:.insteadof", "core.sshcommand",
            "remote.origin.url", "filter.lfs.clean", "gpg.program", "alias.x",
        ]
        let text = AppStore.hostGitNoticeText(
            jNotice(.configRefused, keys: keys), projectName: "Demo", isNucleicControlled: true)
        #expect(text.contains(
            "(credential.….helper, url.….insteadof, core.sshcommand, remote.….url, filter.lfs.clean and 2 more)"))
        for leak in ["h.example", "https", "user@", "/"] { #expect(!text.contains(leak)) }
        // Five or fewer: no count; a key never carries a value.
        let five = AppStore.hostGitNoticeText(
            jNotice(.configRefused, keys: ["core.editor=vim -u x", "a.b", "c.d", "e.f", "g.h"]),
            projectName: "Demo", isNucleicControlled: true)
        #expect(five.contains("(core.editor, a.b, c.d, e.f, g.h)"))
        #expect(!five.contains("vim"))
    }

    /// Section 3.10: no config value reaches a text. Real refusals of a repository whose values hold the marker (a
    /// folder remote's URL, a repository filter's command) post M4 and M12; neither text, nor any kind's with a value
    /// smuggled into its key list, holds the marker. Fails without the body of `hostGitNoticeText`.
    @Test func noValueEverInText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let marker = "VALUE-MARKER-1"
        let config = repo.root + "/.git/config"
        let existing = try String(contentsOfFile: config, encoding: .utf8)
        try (existing
            + "[remote \"origin\"]\n\turl = \(repo.container)/\(marker).git\n"
            + "\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
            + "[filter \"markerf\"]\n\tclean = \(marker) --clean\n")
            .write(toFile: config, atomically: true, encoding: .utf8)
        try repo.write(".gitattributes", "*.dat filter=markerf\n")
        try repo.write("a.dat", "x\n")
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            _ = try? await repo.git.run(["push", "origin", "main"], in: repo.root)
            _ = try? await repo.git.run(["add", "a.dat"], in: repo.root)
        }
        let kinds = Set(capture.notices.map(\.kind))
        #expect(kinds.contains(.localRemote))
        #expect(kinds.contains(.repositoryFilter))
        var notices = capture.notices
        for kind in HostGitNotice.Kind.allCases {
            notices.append(HostGitNotice(
                kind: kind, commonDirectory: repo.root + "/.git", workTree: repo.root,
                redactedKeys: ["core.sshcommand=\(marker)", "credential.\(marker).helper"], verb: "push",
                detail: nil))
        }
        for notice in notices {
            for controlled in [true, false] {
                let text = AppStore.hostGitNoticeText(notice, projectName: "Demo", isNucleicControlled: controlled)
                #expect(!text.isEmpty)
                #expect(!text.contains(marker))
            }
        }
    }

    // MARK: - Part J-2: a Control project stays non-exempt; the notices' gaps; paths that do not exist yet

    /// Item 1. Fails without the stored value in `createProject` (`AppStore.swift`): a project in the control base keeps
    /// `sandbox == nil` and, once its path no longer lies under the base, is exempt. The value reads and runs as none.
    @Test func createdControlProjectCarriesAStoredSandbox() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        // A new folder in the control base (the plain form: no container service needed).
        let created = await store.createProject(
            name: "j-stored-\(scratch.tag)", parentDir: ProjectCloner.controlBase, nucleicControl: false,
            initGitRepo: true)
        defer { if let created { try? FileManager.default.removeItem(atPath: created.rootPath) } }
        let project = try #require(created)
        #expect(project.isNucleicControlled)
        #expect(project.sandbox != nil)
        if !ContainerServiceSettings.sandboxByDefault { #expect(project.sandbox == ProjectSandbox()) }
        let records = try await store.database.loadProjects()
        #expect(records.first { $0.id == project.id }?.sandbox == project.sandbox)
        // As the settings and the spawn gate read it: the same as with no stored value.
        var bare = project
        bare.sandbox = nil
        #expect(project.effectiveSandbox == bare.effectiveSandbox)
        #expect(project.sandbox?.enabled == false || ContainerServiceSettings.sandboxByDefault)
        // A project outside the control base gets none.
        let apart = await store.createProject(
            name: "j-plain-\(scratch.tag)", parentDir: scratch.path("plain"), nucleicControl: false, initGitRepo: false)
        let plain = try #require(apart)
        if !ContainerServiceSettings.sandboxByDefault { #expect(plain.sandbox == nil) }
        #if !os(Linux)
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let control = await store.createProject(
            name: "j-stored-control-\(scratch.tag)", parentDir: nil, nucleicControl: true, initGitRepo: false)
        defer { if let control { try? FileManager.default.removeItem(atPath: control.rootPath) } }
        let controlProject = try #require(control)
        #expect(controlProject.sandbox != nil)
        // The clone into the control base (the local transport only the test override allows).
        let source = scratch.path("j-stored-src-\(scratch.tag)")
        try await jMakeRepository(at: source)
        let cloned = await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            await store.addClonedProject(name: "J stored clone", gitURL: source, nucleicControl: true, destinationParent: nil)
        }
        defer { if let cloned { try? FileManager.default.removeItem(atPath: cloned.rootPath) } }
        let clonedProject = try #require(cloned)
        #expect(clonedProject.sandbox != nil)
        #endif
    }

    #if !os(Linux)
    #endif

    /// Item 1. Fails without the stored value as the trust rule reads it: the snapshot of a Control project whose path is
    /// outside the control base (a changed home folder, a moved base) still lists its folders as agent-writable roots and
    /// does not exempt its repository; with no stored value that project is exempt and a root of nothing.
    @Test func controlProjectOutsideTheControlBaseStaysNonExempt() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let root = scratch.path("j-outside-\(scratch.tag)")
        try await jMakeRepository(at: root)
        let controlBase = scratch.path("j-former-control-base")
        let sessionsRoot = scratch.path("j-sessions")
        // The project as a Control project is stored: the default value. Its path no longer lies under `controlBase`.
        var stored = Project(name: "J outside", rootPath: root, defaultBranch: "main", createdAt: jNow)
        stored.sandbox = ProjectSandbox()
        #expect(!stored.isNucleicControlled)
        let kept = HostGitTrustSnapshot.make(projects: [stored], controlBase: controlBase, sessionsRoot: sessionsRoot)
        #expect(kept.isInsideAgentWritableRoot(root))
        #expect(kept.isInsideAgentWritableRoot(stored.resolvedWorktreeBase))
        #expect(kept.recordedCommonDirectories.contains(root + "/.git"))
        #expect(!kept.exemptCommonDirectories.contains(root + "/.git"))
        // The hole the stored value closes: the same project with none.
        var bare = stored
        bare.sandbox = nil
        let hole = HostGitTrustSnapshot.make(projects: [bare], controlBase: controlBase, sessionsRoot: sessionsRoot)
        #expect(!hole.isInsideAgentWritableRoot(root))
        #expect(hole.exemptCommonDirectories.contains(root + "/.git"))
    }

    /// Item 3. Fails without the resolver in `moveProject`'s guard: the project is at `link/proj` (a link to `real`), the
    /// destination `link/proj/proj` does not exist, and `canonical` leaves it spelled through the link while the project's
    /// folder resolves to `real/proj`, so the move into its own folder went on.
    @Test func moveIntoItsOwnFolderIsRefusedBelowALink() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(
            atPath: scratch.path("real/proj"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: scratch.path("real"))
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(
            name: "J own folder", rootPath: scratch.path("link/proj"), defaultBranch: "main"))
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: scratch.path("link/proj"), isDirectory: true))
        #expect(store.lastError == "Can't move a project inside its own folder.")
        #expect(!FileManager.default.fileExists(atPath: scratch.path("real/proj/proj")))
        #expect(store.project(project.id)?.rootPath == scratch.path("link/proj"))
        // The same for a destination below a folder that does not exist either (still below the project's folder).
        store.lastError = nil
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: scratch.path("real/proj/deeper"), isDirectory: true))
        #expect(store.lastError == "Can't move a project inside its own folder.")
    }

    /// Item 3. Fails without `canonicalAllowingMissing` in `vmShareRoots(for:)`: for a project reached through a link, the
    /// worktree base that does not exist yet was spelled through the link and the root (its existing parent) was not; the
    /// base is now spelled as it will be once it exists, and the spelling does not change when the folder is created.
    @Test func vmShareRootsSpellAMissingWorktreeBaseLikeItsParent() throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(
            atPath: scratch.path("real/proj"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: scratch.path("real"))
        let project = Project(name: "J vm roots", rootPath: scratch.path("link/proj"), defaultBranch: "main", createdAt: jNow)
        let before = SessionController.vmShareRoots(for: project)
        #expect(before.count == 2)
        #expect(before[1] == before[0] + "/.nucleic/worktrees")
        try FileManager.default.createDirectory(
            atPath: scratch.path("real/proj/.nucleic/worktrees"), withIntermediateDirectories: true)
        #expect(SessionController.vmShareRoots(for: project) == before)
        // A base override whose last folder exists is spelled as `canonical` spells it.
        var overridden = project
        overridden.worktreeBase = scratch.path("link")
        #expect(SessionController.vmShareRoots(for: overridden)[1] == GitWorktreeManager.canonical(overridden.resolvedWorktreeBase))
    }

    // MARK: - Part J-3: the launch pass that stores a value on the Control projects that already exist

    /// A store over `database` (a file the test owns, so a second handle on the same path is a second launch).
    private func jMakeStoreOn(_ database: GRDBMetadataStore, transcripts: String) -> AppStore {
        AppStore(
            database: database, worktrees: GitWorktreeManager(now: { jNow }),
            transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { jNow }
        ) { _ in ScriptedBackend { _, _ in } }
    }

    /// A Control project as an earlier build stored it: a new folder in the test process's control base, no sandbox
    /// value (the caller removes the folder).
    private func jStoredControlProject(_ name: String, tag: String, archived: Bool = false) throws -> Project {
        let folder = ProjectCloner.controlBase + "/j-marked-\(name)-\(tag)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var project = Project(name: "J marked \(name)", rootPath: folder, defaultBranch: "main", createdAt: jNow)
        if archived { project.archivedAt = jNow }
        return project
    }

    /// Item 1's launch pass. Fails without `loaded[index].sandbox = ProjectSandbox()` in `loadProjects()` (the project,
    /// active or archived, keeps `sandbox == nil` in the store) and without the `database.saveProject` next to it (the
    /// value is in the store but a second handle on the same database reads `nil`: the next launch would have to redo it).
    @Test func loadProjectsStoresADefaultSandboxOnExistingControlProjects() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let dbPath = scratch.path("nucleic.sqlite")
        let active = try jStoredControlProject("active", tag: scratch.tag)
        let archived = try jStoredControlProject("archived", tag: scratch.tag, archived: true)
        defer {
            for project in [active, archived] { try? FileManager.default.removeItem(atPath: project.rootPath) }
        }
        for project in [active, archived] {
            #expect(project.isNucleicControlled)
            #expect(project.sandbox == nil)
        }
        let database = try GRDBMetadataStore(path: dbPath)
        try await database.saveProject(active)
        try await database.saveProject(archived)
        let store = jMakeStoreOn(database, transcripts: scratch.path("transcripts"))
        await store.loadProjects()
        // In the store, and what the settings and the spawn gate read does not change.
        #expect(store.project(active.id)?.sandbox == ProjectSandbox())
        #expect(store.project(archived.id)?.sandbox == ProjectSandbox())
        #expect(store.projects.first { $0.id == active.id }?.sandbox == ProjectSandbox())
        #expect(store.archivedProjects.first { $0.id == archived.id }?.sandbox == ProjectSandbox())
        #expect(store.project(active.id)?.effectiveSandbox == active.effectiveSandbox)
        // Persisted: a second handle on the same file (a later launch's store, before it loads anything) reads the value.
        let later = try await GRDBMetadataStore(path: dbPath).loadProjects()
        #expect(later.first { $0.id == active.id }?.sandbox == ProjectSandbox())
        #expect(later.first { $0.id == archived.id }?.sandbox == ProjectSandbox())
        // And the store of that launch holds it.
        let second = jMakeStoreOn(try GRDBMetadataStore(path: dbPath), transcripts: scratch.path("transcripts-2"))
        await second.loadProjects()
        #expect(second.project(active.id)?.sandbox == ProjectSandbox())
        withExtendedLifetime((store, second)) {}
    }

    /// Fails without `loaded[index].sandbox == nil` in the pass's `where`: a later load rewrites every Control project (the
    /// database file changes), and a value the user set (an image, host builds off) is overwritten with the default.
    @Test func aSecondLoadWritesNothingAndKeepsAStoredValue() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let dbPath = scratch.path("nucleic.sqlite")
        let bare = try jStoredControlProject("bare", tag: scratch.tag)
        var configured = try jStoredControlProject("configured", tag: scratch.tag)
        defer {
            for project in [bare, configured] { try? FileManager.default.removeItem(atPath: project.rootPath) }
        }
        let own = ProjectSandbox(enabled: true, image: "j-image:1", allowHostExec: false)
        configured.sandbox = own
        let database = try GRDBMetadataStore(path: dbPath)
        try await database.saveProject(bare)
        try await database.saveProject(configured)
        let store = jMakeStoreOn(database, transcripts: scratch.path("transcripts"))
        await store.loadProjects()
        #expect(store.project(bare.id)?.sandbox == ProjectSandbox())
        // A value that is already stored is never replaced by the default.
        #expect(store.project(configured.id)?.sandbox == own)
        #expect(try await database.loadProjects().first { $0.id == configured.id }?.sandbox == own)
        // Nothing left to mark: a second load leaves the database's files as they were (a write changes the
        // modification date of the database file or of its write-ahead log; reads change neither).
        func stamps() -> [String: Date] {
            var found: [String: Date] = [:]
            for path in [dbPath, dbPath + "-wal"] {
                if let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
                    found[path] = date
                }
            }
            return found
        }
        let before = stamps()
        #expect(!before.isEmpty)
        await store.loadProjects()
        #expect(stamps() == before)
        #expect(store.project(bare.id)?.sandbox == ProjectSandbox())
        #expect(store.project(configured.id)?.sandbox == own)
        withExtendedLifetime(store) {}
    }

}

// MARK: - Helpers

private let jNow = Date(timeIntervalSince1970: 1_700_000_000)

/// A fresh folder under the temporary directory, in the file system's spelling (`realpath`), outside every
/// agent-writable root; removed by `remove()`.
private struct JScratch {
    let base: String
    let tag: String

    init() throws {
        tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-j-\(tag)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        base = jRealPath(folder.path)
    }

    func path(_ name: String) -> String { (base as NSString).appendingPathComponent(name) }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

private func jRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// An `AppStore` over an in-memory database and a transcripts folder of the test's own, with an idle backend.
@MainActor
private func jMakeStore(transcripts: String) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { jNow }),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { jNow }
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A repository at `path` on `branch` with one commit, made through the app's runner (outside every root).
private func jMakeRepository(at path: String, branch: String = "main") async throws {
    let git = NucleicCore.GitRunner()
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await git.checked(["init", "-b", branch], in: path)
    try await git.checked(["config", "user.name", "Nucleic Test"], in: path)
    try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: path)
    try await git.checked(["config", "commit.gpgsign", "false"], in: path)
    try "# j\n".write(toFile: (path as NSString).appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    try await git.checked(["add", "-A"], in: path)
    try await git.checked(["commit", "-m", "initial"], in: path)
}

private func jNotice(
    _ kind: HostGitNotice.Kind, detail: String? = nil, keys: [String] = [], verb: String = "commit"
) -> HostGitNotice {
    HostGitNotice(
        kind: kind, commonDirectory: "/tmp/j/p/.git", workTree: "/tmp/j/p", redactedKeys: keys, verb: verb,
        detail: detail)
}

/// Polls `condition` every 10 ms for up to four seconds.
@MainActor
private func jEventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Whether any regular file below `folder` holds `marker`.
private func jTreeContains(_ folder: String, _ marker: String) -> Bool {
    guard let walker = FileManager.default.enumerator(atPath: folder) else { return false }
    let needle = Data(marker.utf8)
    for case let relative as String in walker {
        let path = (folder as NSString).appendingPathComponent(relative)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let data = FileManager.default.contents(atPath: path)
        else { continue }
        if data.range(of: needle) != nil { return true }
    }
    return false
}
#endif
